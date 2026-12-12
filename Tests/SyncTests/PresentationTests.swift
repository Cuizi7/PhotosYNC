import SwiftUI
import XCTest

@MainActor
final class PresentationTests: XCTestCase {
    func testVisibleProgress() async throws {
        var state = ProgressSnapshot()
        XCTAssertNil(state.fraction)
        XCTAssertEqual(state.activity, "正在读取图库")
        state.total = 98_761
        state.checked = 3_420
        state.retryCount = 8
        XCTAssertTrue(state.activity.contains("3,420 / 98,761"))
        XCTAssertEqual(try XCTUnwrap(state.fraction), 3420.0 / 98761, accuracy: 0.0001)
        state.phase = .paused
        XCTAssertEqual(state.checked, 3420)
        state.stage = .sources
        state.discovered = 60
        state.processed = 13
        XCTAssertFalse(state.activity.contains("%"))
        XCTAssertTrue(state.activity.contains("13"))
        state.stage = .completion
        XCTAssertFalse(state.activity.contains("索引"))
    }

    func testOfflineDuringImport() {
        let status = ProgressSnapshot(phase: .syncing, stage: .sources, issues: [
            Issue(stage: .root, path: "/Volumes/NAS", reason: "network"),
            Issue(stage: .read, path: "/Volumes/NAS/sub/a.jpg", reason: "unreadable"),
            Issue(stage: .directory, path: "/Volumes/B/b", reason: "denied"),
            Issue(stage: .read, path: "/Volumes/BB/other.jpg", reason: "other root")
        ])
        XCTAssertEqual(status.sourceStatus("/Volumes/NAS"), "来源目录不可用，等待恢复")
        XCTAssertEqual(status.sourceStatus("/Volumes/B"), "部分子目录不可用")
        XCTAssertEqual(status.sourceStatus("/Volumes/BB"), "1 项文件问题")
        XCTAssertEqual(status.phase, .syncing)
    }

    func testUnconfirmedNeverComplete() async throws {
        let disk = try FixtureDirectory()
        let store = try Store(at: disk.database)
        try store.begin(.create(Import(files: [], photo: Resource(Fixtures.original("plain.jpg")))))
        let state = await SyncRound(store: store, library: FakeLibrary(), encoder: VisualEncoder(modelURL: Fixtures.model))
            .run(sources: [])
        XCTAssertEqual(state.phase, .waiting)
        XCTAssertTrue(state.activity.contains("确认"))
    }

    func testSettingsAndDemoIsolation() async throws {
        var attempts = 0
        let demo = try DesktopSession.open(arguments: ["--demo"]) {
            attempts += 1
            throw SyncProblem("must stay isolated")
        }
        await demo.controller.active?.value
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(demo.demo)
        XCTAssertNil(demo.controller.timer, "Demo must not schedule probing example network paths")
        XCTAssertEqual(demo.controller.snapshot.checked, 3420)
        let menu = StatusMenu(session: demo)
        let settings = SettingsView(session: demo)
        XCTAssertEqual(menu.controller.snapshot, settings.controller.snapshot)
        XCTAssertTrue(menu.controller === settings.controller)
        XCTAssertFalse(demo.login)
        for theme in [ColorScheme.light, .dark] {
            try render(menu, name: "menu", theme: theme, width: 354)
            try render(settings, name: "settings", theme: theme, width: 550)
        }
    }

    func testDemoFilesRemainUntilLastStoreUserFinishes() async throws {
        var session: DesktopSession? = try DesktopSession.open(arguments: ["--demo"]) {
            throw SyncProblem("must stay isolated")
        }
        let controller = try XCTUnwrap(session?.controller)
        await controller.active?.value
        var name: String?
        try controller.store.execute("PRAGMA database_list") { row in name = row.text(2) }
        session = nil
        let path = try XCTUnwrap(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(try controller.store.sources().count, 3)
    }

    private func render<V: View>(_ view: V, name: String, theme: ColorScheme, width: CGFloat) throws {
        let content = view.environment(\.colorScheme, theme)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 100)
        XCTAssertLessThanOrEqual(size.height, 710)
        XCTAssertEqual(size.width, width, accuracy: 1)
        let rect = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = host.appearance
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 3000)
        let folder = Fixtures.repo.appendingPathComponent("work/Rendered")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name)-\(theme == .dark ? "dark" : "light").png"))
    }
}
