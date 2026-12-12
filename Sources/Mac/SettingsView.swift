import SwiftUI

struct SettingsView: View {
    @ObservedObject var session: DesktopSession
    @ObservedObject var controller: SyncController

    init(session: DesktopSession) {
        self.session = session
        controller = session.controller
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if session.access == .authorized {
                SummaryView(state: controller.snapshot)
                Divider()
                folders
                if !controller.snapshot.issues.isEmpty { diagnostics }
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
            Text("来源只读。启用后自动补齐 Live Photo，核对原件后清理被替代的旧项。\n新版不迁移旧记录，可能重新导入。")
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
                    pasteboard.setString(controller.snapshot.issues.map { "\($0.stage.rawValue)  \($0.path)\n\($0.reason)" }
                        .joined(separator: "\n\n"), forType: .string)
                }.buttonStyle(.link)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(controller.snapshot.issues.enumerated()), id: \.offset) { _, problem in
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
