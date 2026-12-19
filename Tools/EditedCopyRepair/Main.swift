import Foundation
import Darwin

@main enum RepairCommand {
    enum Mode: String {
        case preview = "--preview"
        case verify = "--verify"
        case apply = "--apply-129"
        case resume = "--resume"
    }

    static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 1 || args.count == 2,
              let mode = Mode(rawValue: args.count == 2 ? args[1] : "--preview") else {
            throw StorageError("需要本机核对清单目录。支持 --preview、--verify、--apply-129 或 --resume。")
        }
        let incident = try Incident(directory: URL(fileURLWithPath: args[0], isDirectory: true))
        let writing = mode == .apply || mode == .resume
        let store = try Store(at: incident.records, access: writing ? .maintenance : .readOnly)
        if writing {
            try requireRepair(store.acquireWrite(), "已有写入进行中")
        }
        defer { if writing { store.releaseWrite() } }
        let batch = incident.batch
        let state = try batch.state(in: store)
        switch state {
        case .uncertain:
            throw StorageError("有未取得明确系统回执的请求。请人工核对，禁止重复请求或推断成功。")
        case .completed:
            try incident.checkRemoved()
            print("这批已完成，无需再次操作。")
            return
        case .acknowledged:
            try incident.audit(beforeRemoval: false, pending: true)
            guard mode == .resume else {
                print("已有明确的系统成功回执。只允许用 --resume 补做数据库结算。")
                return
            }
        case .ready:
            try requireRepair(mode != .resume, "没有需要补结算的系统成功回执")
            try incident.audit(beforeRemoval: true, pending: false)
            print("128 张实况和 1 段视频。拟保留编辑原件，移除后导入的 129 个副本。")
            print("拟将 257 条成功记录改为跳过，撤销 128 条错误配对，移除 514 条副本缓存。")
            print("78 组定位不同，视频时间相差约 385 秒。保留旧项字段，不迁移副本字段。")
            if mode == .preview { print("只读预览。未读取原件，未提交变更。"); return }
        }
        if writing { try RepairChecks.paused(store) }
        if mode == .apply {
            print("移除会同步到 iCloud 照片。确认已核对清单且保持暂停直至切换到修复版，请输入 CLEAN 129")
            try requireRepair(isatty(STDIN_FILENO) == 1 && readLine() == "CLEAN 129", "未确认，停止")
        }
        let photos = PhotosRepair(incident: incident, store: store)
        try await photos.authorize()
        if mode == .resume { try await photos.finish() }
        else { try await photos.verifyAndSubmit(apply: mode == .apply) }
    }

    static func main() async {
        let status = await Task.detached { () -> Int32 in
            do { try await run(); return 0 }
            catch {
                FileHandle.standardError.write(Data(("停止 · " + error.localizedDescription + "\n").utf8))
                return 1
            }
        }.value
        exit(status)
    }
}
