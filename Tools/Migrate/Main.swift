import Foundation
import Photos

@main
struct Migrate {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count == 5 || (args.count == 6 && ["--verify-media", "--catalog-only"].contains(args[5])),
                  ["preview", "apply"].contains(args[0]), args[1] == "--source", args[3] == "--output",
                  args[0] != "apply" || args.last == "--verify-media" else {
                throw StorageError("用法 migrate.command preview --source 旧库 --output 新库 [--catalog-only | --verify-media]，切换时改为 apply 并指定 --verify-media")
            }
            let source = URL(fileURLWithPath: args[2], isDirectory: false).standardizedFileURL
            let output = URL(fileURLWithPath: args[4], isDirectory: false).standardizedFileURL
            var reader: PhotoKitLibrary?
            var encoder: VisualEncoder?
            if args.count == 6 {
                guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
                    throw StorageError("完整预演需要系统图库读取权限")
                }
                guard let path = ProcessInfo.processInfo.environment["PHOTOSYNC_MIGRATION_MODEL"] else {
                    throw StorageError("请通过 migrate.command 启动")
                }
                reader = PhotoKitLibrary()
                encoder = VisualEncoder(modelURL: URL(fileURLWithPath: path))
            }
            if args[0] == "apply", let reader, let encoder {
                try await Migration.apply(source: source, output: output, library: reader, encoder: encoder)
                print("切换完成，原库备份为 \(output.path).before.sqlite")
                return
            }
            let report: MigrationReport
            if args.last == "--catalog-only", let reader {
                let catalog = try await reader.catalog()
                guard !catalog.isEmpty else { throw StorageError("未取得图库清单") }
                report = try await Migration.preview(source: source, output: output, catalog: catalog)
                print("已核对图库元数据，未读取来源或图库媒体")
            } else {
                report = try await Migration.preview(source: source, output: output, library: reader, encoder: encoder)
            }
            let summary = report.conversion
            print("旧记录 \(summary.records)，来源版本 \(summary.versions)，成功回执 \(summary.receipts)")
            print("关系 \(summary.relationships)，图库对象 \(summary.objects)，逐项放弃 \(summary.discarded)，待核对 \(summary.unresolved)")
            if let scan = report.inspection {
                print("扫描确认旧关系 \(scan.recovered.count)，无效来源文件 \(scan.invalidSources.count)，预计新增 \(scan.proposed.count)")
            }
            print("媒体预演 \(report.inspection != nil)，通过切换检查 \(report.ready)")
            print("本地报告 \(output.path).json")
        } catch {
            FileHandle.standardError.write(Data("迁移停止，\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
