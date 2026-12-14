import SwiftUI
import XCTest

@MainActor
final class PresentationTests: XCTestCase {
    func testVisibleProgress() async throws {
        var state = ProgressSnapshot()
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
        let status = ProgressSnapshot(phase: .syncing, stage: .sources, issues: [
            Issue(stage: .root, path: "/Volumes/NAS", reason: "network"),
            Issue(stage: .read, path: "/Volumes/NAS/sub/a.jpg", reason: "unreadable"),
            Issue(stage: .directory, path: "/Volumes/B/b", reason: "denied"),
            Issue(stage: .read, path: "/Volumes/BB/other.jpg", reason: "other root")
        ])
        XCTAssertEqual(status.sourceStatus("/Volumes/NAS"), "来源目录不可用，等待恢复")
        XCTAssertEqual(status.sourceStatus("/Volumes/B"), "部分子目录不可用")
        XCTAssertEqual(status.sourceStatus("/Volumes/BB"), "1 项文件问题")
    }

    func testProgressNamesOneSourceOrReportsTheNumberOfSources() {
        var state = ProgressSnapshot(phase: .syncing, stage: .sources, sources: [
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
        await waitFor(demo.controller) { $0.fraction != nil && $0.cleanupCount > 0 }
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(demo.demo)
        let menu = StatusMenu(session: demo)
        let settings = SettingsView(session: demo)
        XCTAssertFalse(demo.login)
        for theme in [ColorScheme.light, .dark] {
            let recent = ProgressSnapshot(phase: .complete, stage: .idle, targets: 18, sources: [
                SourceProgress(sourceID: "/Volumes/NAS/旅行照片", discovered: 18, processed: 18, imported: 18)
            ])
            try render(SummaryView(state: recent).frame(width: 320).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "new-source", theme: theme)
            let total = ProgressSnapshot(phase: .syncing, stage: .sources, targets: 18, decisions: ["原件内容相同": 10468],
                                         sources: [
                                            SourceProgress(sourceID: "/1", discovered: 14_787, processed: 9_945, previous: 13, skipped: 9927),
                                            SourceProgress(sourceID: "/2", discovered: 24, processed: 24, skipped: 24),
                                            SourceProgress(sourceID: "/3", discovered: 1222, processed: 1222, previous: 702, skipped: 520)
                                         ] + recent.sources)
            try render(SummaryView(state: total).frame(width: 320).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "all-sources", theme: theme)
            try render(SummaryView(state: total, detailed: true).frame(width: 506).padding().background(Color(nsColor: .windowBackgroundColor)),
                       name: "counts", theme: theme)
            try render(menu, name: "menu", theme: theme)
            try render(settings, name: "settings", theme: theme)
            try render(CleanupReview(session: demo, groups: demo.controller.snapshot.cleanup),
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
