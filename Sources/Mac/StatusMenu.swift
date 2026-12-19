import SwiftUI

extension RoundResult {
    var headline: String {
        if targets > 0 { return "\(phase.rawValue) · 新增 \(targets.formatted()) 项" }
        if phase == .complete && message == nil { return "同步完成 · 无新增" }
        return phase.rawValue
    }

    private var scanSummary: String {
        let scope: String
        switch sources.count {
        case 0: scope = "本轮"
        case 1: scope = (sources[0].sourceID as NSString).lastPathComponent
        default: scope = "\(sources.count) 个来源"
        }
        return "\(scope) · 已处理 \(processed.formatted()) 项"
    }

    var activity: String {
        if let message { return message }
        switch stage {
        case .library:
            guard let total else { return "正在读取图库" }
            let format = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "zh_CN"))
            return "正在建立图库索引 · 已检查 \(checked.formatted(format)) / \(total.formatted(format)) 项"
        case .sources: return scanSummary
        case .completion: return "正在核对替代照片和 Live Photo"
        case .idle:
            if phase == .paused { return "已完成的结果会保留" }
            return scanSummary
        }
    }
}

extension ProgressSnapshot {
    func sourceStatus(_ sourceID: String) -> String? {
        if offlineRoots.contains(sourceID) { return "离线，等待恢复" }
        let related = issues.items.filter { $0.sourceID == sourceID }
        if let notice = related.first(where: \.isSourceNotice) { return notice.reason }
        if related.contains(where: { $0.stage == .directory }) { return "部分子目录不可用" }
        let files = Set(related.filter { $0.stage == .read || $0.stage == .write || $0.stage == .verify }.map(\.path))
        return files.isEmpty ? nil : "\(files.count) 项文件问题"
    }
}

extension RoundResult.Phase {
    var symbol: String {
        switch self {
        case .preparing: return "photo.stack"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .paused: return "pause.fill"
        case .action, .partial: return "exclamationmark"
        case .offline, .awaitingPhotos: return "hourglass"
        case .complete: return "checkmark"
        }
    }

    var color: Color {
        switch self {
        case .offline, .awaitingPhotos, .action, .partial: return .orange
        case .complete: return .green
        case .paused: return .secondary
        default: return .accentColor
        }
    }
}

// A monochrome ribbon and a punched-out mark remain legible when AppKit
// tints the status item on a light, dark or selected menu bar.
struct StatusIcon: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController

    var body: some View {
        let phase = session.access == .authorized ? controller.snapshot.round.phase : .action
        let glyph = controller.sources.isEmpty && phase == .action && session.access == .authorized ? "plus" : phase.symbol
        Image(nsImage: Self.ribbon(glyph)).accessibilityLabel("PhotosYNC · \(phase.rawValue)")
    }

    static func ribbon(_ symbol: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 19, height: 20), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            context.saveGState()
            context.translateBy(x: 1, y: 3)
            context.rotate(by: .pi / 12)
            for y in [0.0, 10.2] {
                context.addPath(CGPath(roundedRect: CGRect(x: 0, y: y, width: 13.3, height: 4.5),
                                       cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
                context.fillPath()
            }
            context.restoreGState()
            context.saveGState()
            context.translateBy(x: 1.6, y: 10.8)
            context.rotate(by: -.pi / 13)
            context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 14, height: 4.3),
                                   cornerWidth: 1.8, cornerHeight: 1.8, transform: nil))
            context.fillPath()
            context.restoreGState()
            context.setBlendMode(.clear)
            context.fillEllipse(in: CGRect(x: 5.2, y: -1.1, width: 15, height: 13.8))
            context.setBlendMode(.normal)
            context.addPath(CGPath(roundedRect: CGRect(x: 6.4, y: 0.4, width: 12.4, height: 11.2),
                                   cornerWidth: 3.6, cornerHeight: 3.6, transform: nil))
            context.fillPath()
            let mark = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
            mark?.draw(in: CGRect(x: 8.2, y: 1.7, width: 8.8, height: 8.6),
                       from: .zero, operation: .destinationOut, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct SummaryView: View {
    let state: ProgressSnapshot
    var detailed = false
    var body: some View {
        let round = state.round
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: round.phase.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(round.phase.color)
                    .frame(width: 32, height: 32)
                    .background(round.phase.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 4) {
                    Text(round.headline).font(.headline)
                    Text(round.activity).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(round.message == nil ? 2 : nil).truncationMode(.middle)
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if round.stage == .library, let fraction = round.fraction {
                ProgressView(value: fraction).progressViewStyle(.linear).tint(round.phase.color)
            } else if round.stage != .idle && round.phase != .paused {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            if round.stage == .library && round.retryCount > 0 {
                Text("\(round.retryCount) 项待重试").foregroundStyle(.secondary).font(.caption)
            }
            if state.limited > 0 || state.conflicts > 0 {
                HStack {
                    if state.limited > 0 { Text("\(state.limited) 项受限") }
                    if state.conflicts > 0 { Text("\(state.conflicts) 组实况照片有冲突") }
                }.foregroundStyle(.secondary).font(.caption)
            }
            if detailed && round.stage != .library && round.discovered > 0 {
                Text("已发现 \(round.discovered) · 跳过 \(round.skipped)")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                if let exact = round.decisions[SkipReason.original.rawValue], exact > 0 {
                    Text("跳过项中有 \(exact) 个原件内容相同").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct SourceLabel: View {
    let folder: SourceFolder
    let state: ProgressSnapshot

    private var progress: String? {
        guard folder.enabled, let item = state.round.sources.first(where: { $0.sourceID == folder.id }) else { return nil }
        switch item.state {
        case .reading: return "已处理 \(item.processed.formatted()) 项 · 已发现 \(item.discovered.formatted()) 项"
        case .finished: return "已处理 \(item.processed.formatted()) 项 · 跳过 \(item.skipped.formatted())"
        default: return nil
        }
    }

    var body: some View {
        let status = folder.enabled ? state.sourceStatus(folder.id) : nil
        let warning = status != nil && !state.offlineRoots.contains(folder.id)
        HStack(spacing: 10) {
            Image(systemName: warning ? "exclamationmark.triangle.fill" : "folder.fill")
                .foregroundStyle(warning ? Color.orange : Color.accentColor).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(folder.id).lineLimit(1).truncationMode(.middle).help(folder.id)
                if let subtitle = status ?? progress {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !folder.enabled { Text("已停用").font(.caption).foregroundStyle(.secondary) }
            }
        }.opacity(folder.enabled ? 1 : 0.6)
    }
}

struct AccessView: View {
    @ObservedObject var session: DesktopSession
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("连接系统照片图库", systemImage: "photo.on.rectangle.angled").font(.headline)
            Text("新版会重新建立索引。启用来源后自动补齐 Live Photo，只有你点击“清理”才会请求删除已被替代的旧项目。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(session.access == .notDetermined ? "授权访问照片…" : "打开照片隐私设置…") {
                session.authorize()
            }.buttonStyle(.borderedProminent)
        }
    }
}

struct StatusMenu: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController

    init(session: DesktopSession) {
        self.session = session
        controller = session.controller
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("PhotosYNC").font(.system(size: 14, weight: .semibold))
                if session.demo { Text("演示").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button { session.showSettings() } label: { Image(systemName: "gearshape") }
                    .help("设置").accessibilityLabel("设置")
            }.buttonStyle(.plain)
            if session.access == .authorized {
                SummaryView(state: controller.snapshot)
                CleanupLink(session: session, controller: controller)
                if !controller.snapshot.issues.items.isEmpty {
                    Button("查看同步问题…") { session.showSettings() }.buttonStyle(.link)
                }
                Divider()
                HStack {
                    Button("立即扫描") { controller.request(.manual) }
                        .disabled(controller.paused).buttonStyle(.borderedProminent)
                    Button(controller.paused ? "继续" : "暂停") {
                        if controller.paused { controller.resume() } else { controller.pause() }
                    }
                    Spacer()
                    Button("管理来源…") { session.showSettings() }
                }
            } else { AccessView(session: session) }
            Divider()
            HStack {
                Button("打开日志") { session.revealLog() }.disabled(session.demo)
                Spacer()
                Button("退出 PhotosYNC") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        }
        .padding(17).frame(width: 354, alignment: .leading)
        .background(.regularMaterial)
        .onAppear { session.refreshSystemState() }
    }
}
