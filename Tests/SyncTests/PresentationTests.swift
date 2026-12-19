import SwiftUI
import XCTest

@MainActor
final class PresentationTests: XCTestCase {
    func testVisibleProgress() async throws {
        var state = RoundResult()
        XCTAssertNil(state.fraction)
        XCTAssertFalse(state.activity.isEmpty)
        state.total = 98_761
        state.checked = 3_420
        state.retryCount = 8
        XCTAssertTrue(state.activity.contains("3,420 / 98,761"))
        XCTAssertEqual(try XCTUnwrap(state.fraction), 3420.0 / 98761, accuracy: 0.0001)
        state.stage = .sources
        state.sources = [SourceProgress(sourceID: "/Examples", discovered: 60, processed: 13)]
        XCTAssertFalse(state.activity.contains("%"))
        XCTAssertTrue(state.activity.contains("13"))
        state.stage = .completion
        XCTAssertFalse(state.activity.contains("索引"))
    }

    func testOfflineDuringImport() {
        let round = RoundResult(phase: .syncing, stage: .sources, issues: [
            Issue(stage: .read, path: "/Volumes/NAS/sub/a.jpg", reason: "unreadable", sourceID: "/Volumes/NAS"),
            Issue(stage: .directory, path: "/Volumes/B/b", reason: "denied", sourceID: "/Volumes/B"),
            Issue(stage: .verify, path: "other.jpg", reason: "other root", sourceID: "/Volumes/BB"),
            Issue(stage: .verify, path: "/Volumes/C/library.jpg", reason: "library")
        ], sources: [SourceProgress(sourceID: "/Volumes/NAS", state: .offline)])
        let status = ProgressSnapshot(round)
        XCTAssertEqual(status.sourceStatus("/Volumes/NAS"), "离线，等待恢复")
        XCTAssertEqual(status.sourceStatus("/Volumes/B"), "部分子目录不可用")
        XCTAssertEqual(status.sourceStatus("/Volumes/BB"), "1 项文件问题")
        XCTAssertNil(status.sourceStatus("/Volumes/C"))
    }

    func testProgressNamesOneSourceOrReportsTheNumberOfSources() {
        var state = RoundResult(phase: .syncing, stage: .sources, sources: [
            SourceProgress(sourceID: "/Volumes/home/Vacation", discovered: 18, processed: 12, imported: 2)
        ])
        XCTAssertTrue(state.activity.contains("Vacation"))
        XCTAssertTrue(state.activity.contains("12"))
        XCTAssertFalse(state.activity.contains("/Volumes"))
        state.targets = 1
        XCTAssertTrue(state.headline.contains("新增 1 项"))
        state.sources.append(SourceProgress(sourceID: "/Volumes/home/Other"))
        XCTAssertTrue(state.activity.contains("2 个来源"))
        state.stage = .idle
        state.phase = .complete
        XCTAssertTrue(state.activity.contains("2 个来源"))
    }

    func testSettingsAndDemoIsolation() async throws {
        var attempts = 0
        let demo = try DesktopSession.open(arguments: ["--demo"]) {
            attempts += 1
            throw SyncProblem("must stay isolated")
        }
        await waitFor(demo.controller) { $0.round.fraction != nil && $0.round.cleanupCount > 0 }
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(demo.demo)
        XCTAssertEqual(demo.controller.snapshot.issues.items.count, 1)
        XCTAssertEqual(demo.controller.snapshot.recoveryRoots, [demo.controller.sources[1].id])
        let menu = StatusMenu(session: demo)
        let settings = SettingsView(session: demo, appInfo: ["CFBundleShortVersionString": "0.5.2", "CFBundleVersion": "38"])
        let denied = try DesktopSession.demoSession(access: .denied)
        let unauthorized = SettingsView(session: denied, appInfo: ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "456"])
        XCTAssertFalse(demo.login)
        let folder = SourceFolder(URL(fileURLWithPath: "/Samples/2022"))
        let live = RoundResult(phase: .complete, stage: .idle, targets: 67,
            decisions: ["原件内容相同": 24], sources: [
                SourceProgress(sourceID: folder.id, state: .finished, discovered: 132, processed: 132,
                               imported: 108, skipped: 24)
            ])
        XCTAssertEqual(live.headline, "同步完成 · 新增 67 项")
        XCTAssertEqual(live.activity, "2022 · 已处理 132 项")
        for theme in [ColorScheme.light, .dark] {
            try render(VStack(alignment: .leading, spacing: 16) {
                SummaryView(state: ProgressSnapshot(live), detailed: true)
                SourceLabel(folder: folder, state: ProgressSnapshot(live))
            }.frame(width: 506).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "live-counts", theme: theme)
            let recent = RoundResult(phase: .complete, stage: .idle, targets: 18, sources: [
                SourceProgress(sourceID: "/Volumes/NAS/旅行照片", discovered: 18, processed: 18, imported: 18)
            ])
            try render(SummaryView(state: ProgressSnapshot(recent)).frame(width: 320).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "new-source", theme: theme)
            let total = RoundResult(phase: .syncing, stage: .sources, targets: 18, decisions: ["原件内容相同": 10468],
                                         sources: [
                                            SourceProgress(sourceID: "/1", discovered: 14_787, processed: 9_945, previous: 13, skipped: 9927),
                                            SourceProgress(sourceID: "/2", discovered: 24, processed: 24, skipped: 24),
                                            SourceProgress(sourceID: "/3", discovered: 1222, processed: 1222, previous: 702, skipped: 520)
                                         ] + recent.sources)
            try render(SummaryView(state: ProgressSnapshot(total)).frame(width: 320).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "all-sources", theme: theme)
            try render(SummaryView(state: ProgressSnapshot(total), detailed: true).frame(width: 506).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "counts", theme: theme)
            try render(menu, name: "menu", theme: theme)
            try render(settings, name: "settings", theme: theme)
            try render(unauthorized, name: "settings-unauthorized", theme: theme)
            try render(CleanupReview(session: demo, groups: demo.controller.snapshot.round.cleanup),
                       name: "cleanup", theme: theme)
            let keep = Asset(id: "large", name: "IMG_0006.HEIC", kind: .photo, revision: "1", live: true)
            let old = Asset(id: "copy", name: keep.name, kind: .photo, revision: nil, live: true)
            var pair = PairRecord(identity: "demo", target: keep.id, members: [old.id], audio: true, status: .verify)
            pair.details = [
                keep.id: PhotoDetail(Fingerprint(width: 4032, height: 3024, vector: [], digest: Data()), bytes: 5_100_000),
                old.id: PhotoDetail(Fingerprint(width: 2048, height: 1536, vector: [], digest: Data()), bytes: 1_600_000)
            ]
            let group = CleanupGroup(target: keep, old: [old], evidence: .live(pair, natives: [keep, old]))
            try render(CleanupReview(session: demo, groups: [group]), name: "live-copies", theme: theme)

            let photo = Asset(id: "still", name: "远山-大尺寸.jpg", kind: .photo, revision: "1")
            let edited = Asset(id: "edited", name: "远山-长焦-调整色调-编辑版本.jpg", kind: .photo, revision: "1", edited: true)
            let upgrade = PhotoUpgrade(winner: ContentID(byteCount: 5_100_000, digest: Data([1])),
                                       old: [edited.id: ContentID(byteCount: 1_600_000, digest: Data([2]))])
            let details = [photo.id: group.details[keep.id], edited.id: group.details[old.id]].compactMapValues { $0 }
            let stillGroup = CleanupGroup(target: photo, old: [edited], evidence: .photo(upgrade, details: details))
            try render(CleanupReview(session: demo, groups: [group, stillGroup]), name: "mixed-cleanup", theme: theme)
        }
    }

    private func render<V: View>(_ view: V, name: String, theme: ColorScheme) throws {
        let content = view.environment(\.colorScheme, theme)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertLessThanOrEqual(size.height, 710)
        XCTAssertGreaterThan(size.width, 0)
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
        let folder = Fixtures.repo.appendingPathComponent("work/Rendered")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name)-\(theme == .dark ? "dark" : "light").png"))
    }
}
