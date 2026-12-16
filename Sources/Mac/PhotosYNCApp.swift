import SwiftUI
import Photos
import ServiceManagement

@MainActor
final class DesktopSession: ObservableObject {
    let controller: SyncController
    let demo: Bool
    @Published private(set) var login = false
    @Published private(set) var access: PHAuthorizationStatus = .notDetermined
    @Published var notice: String?
    @Published var review: Review?
    struct Review: Identifiable {
        let id = UUID()
        let groups: [CleanupGroup]
    }
    private var settings: NSWindow?
    private var observers = [NSObjectProtocol]()

    private init(controller: SyncController, demoAccess: PHAuthorizationStatus? = nil) {
        self.controller = controller
        demo = demoAccess != nil
        if let demoAccess {
            access = demoAccess
        } else {
            refreshSystemState()
            let wake = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.controller.request(.wake) }
            }
            observers.append(wake)
        }
        if access == .authorized { controller.request(.start) }
    }

    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    static func open(arguments: [String], production: () throws -> DesktopSession) throws -> DesktopSession {
        guard arguments.contains("--demo") else { return try production() }
        return try demoSession(access: .authorized)
    }

    static func demoSession(access: PHAuthorizationStatus) throws -> DesktopSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try Store(at: root.appendingPathComponent("demo.sqlite")) {
            try? FileManager.default.removeItem(at: root)
        }
        let paths = ["/Volumes/Home/Photos/MobileBackup/Camera", "/Volumes/Archive/家庭照片与视频/旅行/相机备份",
                     "/Volumes/Home/Scans/Film"]
        try store.setSources(paths.map { SourceFolder(URL(fileURLWithPath: $0, isDirectory: true)) })
        let target = Asset(id: "kept", name: "IMG_0828.HEIC", kind: .photo, revision: "1", live: true)
        let pair = PairRecord(identity: "demo", target: target.id, members: ["still", "movie"], audio: true, status: .verify)
        let example = CleanupGroup(
            target: target,
            old: [Asset(id: "still", name: "IMG_0828.HEIC", kind: .photo, revision: "1"),
                  Asset(id: "movie", name: "IMG_0828.MOV", kind: .video, revision: "1")],
            evidence: .live(pair, natives: [target]))
        let controller = try SyncController(store: store, automatic: false) { _, _, _, _ in
            RoundResult(total: 98_761, checked: 3_420, retryCount: 2, issues: [
                Issue(stage: .root, path: paths[1], reason: "网络目录暂时不可用", sourceID: paths[1]),
                Issue(stage: .read, path: paths[2] + "/2024/11/Scan_0128.jpg", reason: "读取文件失败", sourceID: paths[2])
            ], cleanup: [example])
        }
        return DesktopSession(controller: controller, demoAccess: access)
    }

    static func production() throws -> DesktopSession {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("PhotosYNC-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try Store(at: root.appendingPathComponent("records.sqlite"))
        let log = SyncLog(folder: root.appendingPathComponent("Logs"))
        guard let model = Bundle.main.url(forResource: "SSCDLarge", withExtension: "mlmodelc") else {
            throw MediaError.unavailable
        }
        let encoder = VisualEncoder(modelURL: model)
        let library = PhotoKitLibrary()
        let reads = SourceReads()
        let controller = try SyncController(store: store, log: log, reads: reads) { sources, budget, permit, report in
            let round = SyncRound(store: store, library: library, encoder: encoder, budget: budget,
                                  reads: reads, permit: permit)
            return await round.run(sources: sources, report: report)
        }
        return DesktopSession(controller: controller)
    }

    func refreshSystemState() {
        guard !demo else { return }
        let wasDenied = access != .authorized
        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        login = SMAppService.mainApp.status == .enabled
        if wasDenied && access == .authorized && !controller.isRunning { controller.request(.start) }
    }

    func authorize() {
        guard !demo else { return }
        if access == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] _ in
                Task { @MainActor in self?.refreshSystemState() }
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLogin(_ selected: Bool) {
        guard !demo else { return }
        Task {
            do {
                if selected { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
                if SMAppService.mainApp.status == .requiresApproval {
                    notice = "请在系统设置的登录项中允许 PhotosYNC。"
                }
            } catch { notice = error.localizedDescription }
            refreshSystemState()
        }
    }

    func showSettings() {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(session: self)))
            window.title = "PhotosYNC 设置"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settings = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    func showCleanup() {
        showSettings()
        review = Review(groups: controller.snapshot.round.cleanup)
    }

    func revealLog() {
        guard !demo, let folder = controller.log?.folder else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { notice = error.localizedDescription }
    }
}

#if !TESTING
@main
struct PhotosYNCApp: App {
    private let startup: Result<DesktopSession, Error>

    init() {
        startup = Result {
            try DesktopSession.open(arguments: CommandLine.arguments, production: DesktopSession.production)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            switch startup {
            case .success(let session): StatusMenu(session: session)
            case .failure(let error):
                VStack(alignment: .leading, spacing: 12) {
                    Label("PhotosYNC 无法启动", systemImage: "exclamationmark.triangle")
                    Text(error.localizedDescription).textSelection(.enabled)
                    Button("退出") { NSApp.terminate(nil) }
                }.frame(width: 280).padding()
            }
        } label: {
            switch startup {
            case .success(let session): StatusIcon(session: session, controller: session.controller)
            case .failure: Image(systemName: "exclamationmark.triangle")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
#endif
