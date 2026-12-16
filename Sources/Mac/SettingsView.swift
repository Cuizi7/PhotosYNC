import SwiftUI

struct SettingsView: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController
    private let version: String?

    init(session: DesktopSession, appInfo: [String: Any]? = Bundle.main.infoDictionary) {
        self.session = session
        controller = session.controller
        if let release = appInfo?["CFBundleShortVersionString"] as? String,
           let build = appInfo?["CFBundleVersion"] as? String {
            version = "v\(release) (\(build))"
        } else {
            version = nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if session.access == .authorized {
                SummaryView(state: controller.snapshot, detailed: true)
                CleanupLink(session: session, controller: controller)
                Divider()
                folders
                if !controller.snapshot.issues.items.isEmpty { diagnostics }
            } else {
                AccessView(session: session)
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Toggle("登录时启动 PhotosYNC", isOn: Binding(get: { session.login }, set: session.setLogin))
                    .disabled(session.demo)
                HStack {
                    Text("图像处理内存上限")
                    Spacer()
                    Picker("内存上限", selection: Binding(get: { controller.budget }, set: { bytes in
                        attempt { try controller.setBudget(bytes) }
                    })) {
                        ForEach(SyncController.budgets, id: \.self) { size in
                            Text(size < 1 << 30 ? "512 MiB" : "\(size >> 30) GiB").tag(size)
                        }
                    }.labelsHidden().frame(width: 116)
                }
                Text("用于图像解码和判重。模型与图库缓存会额外占用内存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("打开日志") { session.revealLog() }.disabled(session.demo)
                if let version {
                    Text(version).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if session.access == .authorized {
                    Button(controller.paused ? "继续" : "暂停") {
                        if controller.paused { controller.resume() } else { controller.pause() }
                    }
                    Button("立即扫描") { controller.request(.manual) }
                        .disabled(controller.paused).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22).frame(width: 550, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(item: $session.review) { selection in
            CleanupReview(session: session, groups: selection.groups)
        }
        .onAppear { session.refreshSystemState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            session.refreshSystemState()
        }
        .alert("PhotosYNC", isPresented: Binding(get: { session.notice != nil },
                                                 set: { if !$0 { session.notice = nil } })) {
            Button("好") { session.notice = nil }
        } message: { Text(session.notice ?? "") }
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("来源目录").font(.headline)
                Spacer()
                Button { pick() } label: { Label("添加目录…", systemImage: "plus") }
                    .disabled(session.demo)
            }
            if controller.sources.isEmpty {
                Text("选择本地或已挂载的网络目录，PhotosYNC 每 30 分钟检查一次。")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(controller.sources) { folder in
                            HStack {
                                SourceLabel(folder: folder, state: controller.snapshot)
                                Spacer(minLength: 8)
                                Toggle("启用来源", isOn: Binding(get: { folder.enabled }, set: { value in
                                    var folders = controller.sources
                                    guard let index = folders.firstIndex(of: folder) else { return }
                                    folders[index].enabled = value
                                    attempt { try controller.setSources(folders) }
                                })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                                Button {
                                    attempt { try controller.setSources(controller.sources.filter { $0.id != folder.id }) }
                                } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }.buttonStyle(.plain).help("移除来源，保留同步记录")
                            }.padding(.horizontal, 12).frame(height: 48)
                            if folder.id != controller.sources.last?.id { Divider().padding(.leading, 40) }
                        }
                    }
                }.frame(height: CGFloat(min(4, controller.sources.count)) * 49)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            }
            Text("来源只读。跳过 TIFF、PSD 和 RAW。自动补齐 Live Photo，清理由你发起。\n新版不迁移旧记录，可能重新导入。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("同步问题").font(.headline)
                Spacer()
                Button("复制详情") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(controller.snapshot.issues.items.map { "\($0.stage.rawValue)  \($0.path)\n\($0.reason)" }
                        .joined(separator: "\n\n"), forType: .string)
                }.buttonStyle(.link)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(controller.snapshot.issues.items.enumerated()), id: \.offset) { _, problem in
                        Text("\(problem.stage.rawValue) · \(problem.path)\n\(problem.reason)")
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.font(.callout).foregroundStyle(.secondary).frame(height: 78)
        }
    }

    private func attempt(_ update: () throws -> Void) {
        do { try update() } catch { session.notice = error.localizedDescription }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK else { return }
            let additions = panel.urls.map { SourceFolder($0) }
            Task {
                do {
                    try await Task.detached { for folder in additions { try folder.check() } }.value
                    try controller.setSources(controller.sources + additions)
                } catch { session.notice = error.localizedDescription }
            }
        }
    }
}

struct CleanupLink: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController

    var body: some View {
        if let notice = controller.cleanupNotice {
            Text(notice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if controller.snapshot.round.cleanupCount > 0 {
            HStack {
                Label("\(controller.snapshot.round.cleanupCount) 个旧项目可清理", systemImage: "list.bullet.rectangle")
                Spacer()
                Button("查看…") { session.showCleanup() }.buttonStyle(.link)
            }
        }
    }
}

struct CleanupReview: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController
    let groups: [CleanupGroup]
    @Environment(\.dismiss) private var dismiss
    @State private var showEditConfirmation = false

    init(session: DesktopSession, groups: [CleanupGroup]) {
        self.session = session
        self.controller = session.controller
        self.groups = groups
    }

    private func description(_ asset: Asset, in group: CleanupGroup) -> String {
        guard let detail = group.details[asset.id] else { return asset.name }
        let size = ByteCountFormatter.string(fromByteCount: Int64(detail.bytes), countStyle: .file)
        return "\(asset.name)  ·  \(detail.width) × \(detail.height)  ·  \(size)"
    }

    private var canSubmit: Bool {
        !session.demo && session.access == .authorized && controller.canClean && groups == controller.snapshot.round.cleanup
    }

    private func submit(confirmingEdits: Bool = false) {
        guard canSubmit else { return }
        controller.clean(groups, confirmingEdits: confirmingEdits)
        dismiss()
    }

    var body: some View {
        let changed = groups != controller.snapshot.round.cleanup
        let count = groups.reduce(0) { $0 + $1.old.count }
        let editedCount = groups.reduce(0) { $0 + $1.old.filter(\.edited).count }
        VStack(alignment: .leading, spacing: 14) {
            Text("核对可清理的旧项目").font(.title3.bold())
            Text("仅从系统图库删除列出的项目，来源文件保持原样。删除后可能丢失标题等信息。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if groups.contains(where: { $0.old.contains(where: \.live) }) {
                Label("实况副本的动作或声音可能不同。删除后只保留选中版本的动作和声音。", systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if editedCount > 0 {
                Label("\(editedCount) 个旧项目带有编辑记录，清理会删除这些记录。", systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(groups) { group in
                        let target = group.target
                        Label("\(target.live ? "保留实况照片" : "保留照片")  \(description(target, in: group))",
                              systemImage: target.live ? "livephoto" : "photo").font(.headline)
                        ForEach(group.old) { item in
                            HStack(alignment: .firstTextBaseline) {
                                Text(item.live ? "删除实况照片" : (item.kind == .photo ? "删除照片" : "删除视频")).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(description(item, in: group)).textSelection(.enabled)
                                    if item.edited {
                                        Text("将丢失编辑记录").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.padding(.leading, 22)
                        }
                        Divider()
                    }
                }.padding(12)
            }.frame(height: min(300, CGFloat(groups.count * 50 + count * 26 + editedCount * 18)))
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            HStack {
                if changed { Text("列表已更新，请重新查看").foregroundStyle(.secondary) }
                else if !controller.canClean { Text("同步中、暂停或等待确认时无法清理").foregroundStyle(.secondary) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("清理 \(count) 项", role: .destructive) {
                    if editedCount > 0 { showEditConfirmation = true }
                    else { submit() }
                }.disabled(!canSubmit)
            }
        }.padding(20).frame(width: 510)
            .background(Color(nsColor: .windowBackgroundColor))
            .alert("删除编辑记录？", isPresented: $showEditConfirmation) {
                Button("返回核对", role: .cancel) {}
                Button("确认清理", role: .destructive) { submit(confirmingEdits: true) }.disabled(!canSubmit)
            } message: {
                Text("将从系统图库清理 \(count) 个项目，其中 \(editedCount) 个项目的编辑记录会一并删除。")
            }
    }
}
