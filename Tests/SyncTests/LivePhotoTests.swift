import XCTest

final class LivePhotoTests: XCTestCase {
    let identity = "11111111-2222-3333-4444-555555555555"
    let fake = FakeLibrary()
    var disk: FixtureDirectory!
    var store: Store!
    var enabled = true

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        store = try Store(at: disk.database)
    }

    func session() async throws -> LivePhoto {
        let index = LibraryIndex(store, fake, VisualEncoder(modelURL: Fixtures.model))
        for item in fake.items.values where fake.denied[item.asset.id] == nil {
            let asset = item.asset
            let info = try await Media.inspect(item.files[.original]!, kind: asset.kind)
            try store.saveInfo(info, key: asset.key, part: .original, version: asset.revision)
            try store.savePrint(nil, key: asset.key, part: .original, version: asset.revision)
        }
        try await index.refresh(fake.catalog()) { _ in }
        return LivePhoto(index, writer: LibraryWriter(store, fake)) { self.enabled }
    }

    func candidate(_ name: String) async throws -> Candidate {
        let file = try disk.put("source/" + name, name)
        let kind = try XCTUnwrap(MediaKind.of(file))
        let original = try SourceFile(folder: SourceFolder(file.deletingLastPathComponent()), url: file, kind: kind)
        return Candidate(file: original, analysis: Analysis(info: try await Media.inspect(file, kind: kind)))
    }

    func testPairFirst() async throws {
        let inputs = try await [candidate("paired.heic"), candidate("paired.mov")]
        let live = try await session()
        let decision = try await live.resolve(inputs)
        XCTAssertEqual(decision, .created)
        XCTAssertEqual(fake.writes, [["paired.heic", "paired.mov"]])
        XCTAssertTrue(fake.items["created-0"]?.asset.live == true)
        fake.items["created-0"] = nil
        let restarted = try await session()
        let next = try await restarted.resolve(inputs)
        XCTAssertNotEqual(next, .created)
        XCTAssertEqual(fake.writes.count, 1)
    }

    func testExistingTarget() async throws {
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        let inputs = try await [candidate("paired.jpg"), candidate("paired.mov")]
        let live = try await session()
        let result = try await live.resolve(inputs)
        XCTAssertEqual(result, .covered)
        XCTAssertNil(try store.success(inputs[0].file))
        let other = try await candidate("paired.heic")
        let conflict = try await live.resolve([other, inputs[1]])
        XCTAssertEqual(conflict, .waiting)
        fake.add("paired.jpg", id: "second", paired: "paired.mov")
        let ambiguous = try await session().resolve(inputs)
        XCTAssertEqual(ambiguous, .waiting)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLaterHalfAfterRestart() async throws {
        fake.add("paired.mov", id: "old-movie")
        let still = try await candidate("paired.heic")
        let live = try await session()
        let result = try await live.resolve([still])
        XCTAssertEqual(result, .later)
        XCTAssertTrue(fake.writes.isEmpty)
        fake.playback = false
        let pending = try await live.finish([PairGroup(id: identity, inputs: [still])])
        XCTAssertEqual(pending.retired, 0)
        XCTAssertEqual(fake.writes, [["paired.heic", "paired.mov"]])
        XCTAssertEqual(try store.pair(identity)?.status, .verify)
        fake.playback = true
        let resumed = try await session().finish([])
        XCTAssertEqual(resumed.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["old-movie"])
        XCTAssertEqual(fake.writes.count, 2)
        let reads = fake.reads.count
        _ = try await session().finish([])
        XCTAssertEqual(fake.reads.count, reads)
    }

    func testUnknownIdentity() async throws {
        fake.add("paired.jpg", id: "cloud", paired: "paired.mov")
        fake.denied["cloud"] = [.original]
        let live = try await session()
        let unknown = try await live.resolve([candidate("paired.jpg"), candidate("paired.mov")])
        let ordinary = try await live.resolve([candidate("above.mov")])
        XCTAssertEqual(unknown, .waiting)
        XCTAssertEqual(ordinary, .ordinary)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLiveComparisonTimesOutOnlyWhenReadsStopProgressing() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        let input = try await candidate("paired.mov")
        let index = try await session().index
        let lock = NSLock()
        var time = 0.0
        let reads = SourceReads(clock: { lock.withLock { time } })
        let writer = LibraryWriter(store, fake, reads: reads)
        let live = LivePhoto(index, writer: writer) {
            // Simulate 20 seconds per read, including the last read at EOF.
            if reads.occupied > 0 {
                let elapsed = lock.withLock { time += 20; return time }
                if elapsed == 40 { Thread.sleep(forTimeInterval: 0.55) }
            }
            return true
        }
        let result = try await live.resolve([input])
        XCTAssertEqual(result, .covered)
        XCTAssertEqual(try store.pair(identity)?.covered[input.file.fileKey], input.file.stamp)
    }

    func testProtectOriginals() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.add("paired.heic", id: "different")
        fake.add("paired.mov", id: "protected")
        fake.items["protected"]?.asset.protected = true
        fake.add("paired.jpg", id: "extra")
        fake.items["extra"]?.asset.extraMotion = true
        fake.items["extra"]?.files[.motion] = Fixtures.original("above.mov")
        fake.add("paired.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        let summary = try await session().finish([])
        XCTAssertEqual(summary.retired, 0)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        XCTAssertEqual(fake.items.count, 5)
    }

    func testSharedOrSyncedTargetDoesNotAuthorizeLocalDeletion() async throws {
        fake.add("paired.jpg", id: "shared", paired: "paired.mov")
        fake.items["shared"]?.asset.protected = true
        fake.add("paired.mov", id: "local")
        let summary = try await session().finish([])
        XCTAssertEqual(summary.retired, 0)
        XCTAssertNotNil(fake.items["local"])
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testMissingHalfIsNotAnError() async throws {
        fake.add("paired.mov", id: "orphan")
        let summary = try await session().finish([])
        XCTAssertEqual(summary.issues, [])
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSecondUnidentifiedNativePreventsDeletion() async throws {
        fake.add("paired.jpg", id: "known", paired: "paired.mov")
        fake.add("paired.heic", id: "unknown", paired: "paired.mov")
        fake.denied["unknown"] = [.original]
        fake.add("paired.mov", id: "local")
        _ = try await session().finish([])
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testProtectedSiblingDoesNotBlockVerifiedOldAsset() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.add("paired.jpg", id: "shared")
        fake.add("paired.mov", id: "local")
        fake.sharedIDs.insert("shared")
        _ = try await session().finish([])
        XCTAssertEqual(fake.deletedIDs, ["local"])
        XCTAssertNotNil(fake.items["shared"])
        let reads = fake.reads.count
        _ = try await session().finish([])
        XCTAssertEqual(fake.reads.count, reads)
    }

    func testOnlyGallerySinglesAndVerifiedDualResource() async throws {
        fake.add("paired.jpg", id: "still")
        fake.add("paired.mov", id: "movie")
        let summary = try await session().finish([])
        XCTAssertEqual(summary.retired, 2)
        XCTAssertEqual(Set(fake.deletedIDs), ["still", "movie"])
        fake.add("paired.jpg", id: "extra")
        fake.items["extra"]?.asset.extraMotion = true
        fake.items["extra"]?.files[.motion] = Fixtures.original("paired.mov")
        _ = try await session().finish([])
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertNotNil(fake.items["created-0"])
    }

    func testChangeInsideDeleteBlock() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        fake.beforeWrite = { self.enabled = false }
        defer { fake.beforeWrite = nil }
        _ = try? await session().finish([])
        XCTAssertFalse(enabled)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        enabled = true
        fake.beforeWrite = { self.fake.items["old"]?.asset.revision = "changed" }
        _ = try? await session().finish([])
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }
}
