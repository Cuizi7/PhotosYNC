import XCTest

final class IndexTests: SyncTestCase {
    func testEditedResourceReadsAreDemandDriven() async throws {
        let output = try disk.secondPair(in: "edits")
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.items["live"]?.asset.edited = true
        fake.items["live"]?.files[.edit] = output.photo
        fake.items["live"]?.files[.editMotion] = output.movie
        fake.add("above.mov", id: "clip")
        fake.items["clip"]?.asset.edited = true
        fake.items["clip"]?.files[.edit] = Fixtures.original("below.mov")
        func extraDownloads() -> Int {
            fake.reads.filter { $0.1 == .editMotion || ($0.0 == "clip" && $0.1 == .edit) }.count
        }
        _ = await scan([])
        XCTAssertEqual(extraDownloads(), 0)
        try disk.put("a/original.mov", "above.mov")
        try disk.put("a/other.mov", "missing-time.mov")
        _ = await scan()
        XCTAssertEqual(extraDownloads(), 0)
        _ = try disk.secondPair(in: "a")
        try disk.put("a/video.mov", "below.mov")
        fake.reportsSizes = false
        let result = await scan()
        XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 3)
        XCTAssertEqual(extraDownloads(), 2)
        try await restart()
        let warm = await scan()
        XCTAssertEqual(warm.decisions["与图库编辑版内容相同"], 3)
        XCTAssertEqual(extraDownloads(), 2)
    }

    func testFullyCachedCatalogStillReportsAllCheckedWithoutReadingOriginals() async throws {
        fake.add("plain.jpg", id: "still")
        fake.add("above.mov", id: "movie")
        let first = await scan()
        XCTAssertEqual(first.checked, 2)
        try await restart()
        fake.reads.removeAll()
        let warm = await scan()
        XCTAssertEqual(warm.checked, 2)
        XCTAssertEqual(warm.total, 2)
        XCTAssertTrue(fake.reads.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testResumeReadsOnlyUnfinishedOrChangedResources() async throws {
        fake.add("plain.jpg", id: "done")
        fake.add("paired.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.edit] = Fixtures.original("plain.jpg")
        fake.denied["edited"] = [.edit]
        let first = await scan()
        XCTAssertEqual(first.checked, 2)
        XCTAssertEqual(first.retryCount, 1)
        try await restart()
        fake.reads = []
        fake.denied = [:]
        let resumed = await scan()
        XCTAssertEqual(resumed.phase, .complete)
        XCTAssertEqual(fake.reads.map(\.part), [.edit])
        fake.items["done"]?.asset.revision = nil
        fake.reads = []
        _ = await scan()
        _ = await scan()
        XCTAssertEqual(fake.reads.map(\.id), ["done", "done"])
    }

    func testUnchangedVisualInputStillMatchesWithoutModel() async throws {
        fake.add("plain.jpg", id: "original")
        try disk.put("a/copy.jpg")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        fake.items["original"]?.asset.revision = "2"
        let missing = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let reused = await SyncRound(store: store, library: fake, encoder: missing).run(sources: [source])
        XCTAssertEqual(reused.phase, .complete)
        XCTAssertEqual(reused.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOldMemoryLimitIsRetriedOnBothSidesWithoutChangingBudgetOrReimporting() async throws {
        fake.add("plain.jpg", id: "photo")
        try disk.put("a/copy.jpg")
        // Different bytes exercise both sides of the visual fallback. The library copy wins.
        let larger = try disk.put("library.jpg")
        try (Data(contentsOf: larger) + Data([0])).write(to: larger)
        fake.items["photo"]?.files[.original] = larger
        let first = await scan(budget: 1)
        XCTAssertEqual(first.limited, 2)
        // Simulate the old estimator rejecting both originals at the configured budget.
        try SQLiteFixture(disk.database).execute("UPDATE analysis SET rule='sscd320-v1', width=4294967296 WHERE kind='limit'")
        try await restart()
        fake.reads = []
        let resumed = await scan(budget: 4 << 30)
        XCTAssertEqual(resumed.limited, 0)
        XCTAssertEqual(resumed.skipped, 1)
        XCTAssertEqual(fake.reads.count, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLimitedImageRetainsPairingIdentityAcrossRestart() async throws {
        fake.add("paired.heic", id: "native", paired: "paired.mov")
        for _ in 0..<2 {
            let result = await scan(budget: 1)
            XCTAssertEqual(result.limited, 1)
            XCTAssertEqual(result.retryCount, 0)
        }
        XCTAssertEqual(fake.reads.count, 1)
        try await restart()
        fake.denied["native"] = [.original]
        _ = try disk.secondPair(in: "a")
        let offline = await scan()
        XCTAssertEqual(offline.retryCount, 1)
        XCTAssertEqual(offline.imported, 2, "An identified offline native must not block an unrelated pair")
        XCTAssertEqual(fake.items.values.filter(\.asset.live).count, 2)
        fake.denied = [:]
        let ready = await scan()
        XCTAssertEqual(ready.phase, .complete)
        XCTAssertEqual(ready.limited, 0)
    }

    func testEarlierVisualResultStillPreventsImportWhenMetadataIsUnavailable() async throws {
        let asset = fake.add("plain.jpg", id: "visual")
        let url = try disk.put("a/copy.jpg")
        let fingerprint = try await encoder.encode(url, budget: 2 << 30)
        try store.savePrint(XCTUnwrap(fingerprint), key: asset.key, part: .original, version: asset.revision)
        fake.denied[asset.id] = [.original]
        let result = await scan()
        XCTAssertEqual(result.retryCount, 1)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testVideoAliasCannotOverrideConflictingCaptureTimes() throws {
        let file = try SourceFile(folder: source, url: disk.put("a/camera.mov", "above.mov"), kind: .video)
        let returned = fake.add("above.mov", id: "returned")
        let index = LibraryIndex(store, fake, encoder)
        func metadata(_ second: Int64) -> Analysis { Analysis(info: MediaInfo(kind: .video, second: second)) }
        try index.register(returned, analysis: metadata(10), sourceName: file.name)
        XCTAssertEqual(index.videoTarget(Candidate(file: file, analysis: metadata(10))), returned.id)
        XCTAssertNil(index.videoTarget(Candidate(file: file, analysis: metadata(11))))
    }

    func testOversizeOriginalWaitsForRevisionButBusySpaceRetries() async throws {
        fake.add("plain.jpg", id: "original")
        fake.readFailure = MediaError.originalTooLarge
        // The streaming reader is independent of the staging quota.
        fake.digestOnly = { _, _ in try Resource(Fixtures.original("plain.jpg")).contentID() }
        for _ in 0..<2 {
            let state = await scan()
            XCTAssertEqual(state.limited, 1)
            XCTAssertEqual(state.retryCount, 0)
        }
        XCTAssertEqual(fake.reads.count, 1)
        fake.items["original"]?.asset.revision = "changed"
        fake.readFailure = MediaError.spaceBusy
        let busy = await scan()
        XCTAssertEqual(busy.retryCount, 1)
        XCTAssertEqual(busy.limited, 0)
        fake.readFailure = nil
        let ready = await scan()
        XCTAssertEqual(ready.phase, .complete)
        XCTAssertEqual(ready.limited, 0)
    }
}
