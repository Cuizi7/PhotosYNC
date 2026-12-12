import XCTest

final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func on() -> Bool { lock.withLock { active } }
    func off() { lock.withLock { active = false } }
}

final class RoundTests: XCTestCase {
    var disk: FixtureDirectory!
    var store: Store!
    let fake = FakeLibrary()
    let encoder = VisualEncoder(modelURL: Fixtures.model)
    var source: SourceFolder!
    var other: SourceFolder!

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        store = try Store(at: disk.database)
        source = SourceFolder(try disk.directory("a"))
        other = SourceFolder(try disk.directory("b"))
        try store.setSources([source, other])
    }

    private func round() -> SyncRound { SyncRound(store: store, library: fake, encoder: encoder) }

    func testPhaseOrder() async throws {
        try disk.put("a/x.heic", "paired.heic")
        try disk.put("a/end.mov", "paired.mov")
        fake.add("above.mov", id: "other")
        var phases = [ProgressSnapshot.Stage]()
        var earlyWrites = 0
        let state = await round().run(sources: [source]) { snapshot in
            if snapshot.stage != phases.last { phases.append(snapshot.stage) }
            if snapshot.stage == .library { earlyWrites += self.fake.physicalWrites }
        }
        XCTAssertEqual(phases, [.library, .sources, .completion])
        XCTAssertEqual(earlyWrites, 0)
        XCTAssertEqual(state.phase, .complete)
        XCTAssertEqual(fake.writes, [["x.heic", "end.mov"]])
        XCTAssertEqual(state.imported, 2)
        fake.items["created-0"] = nil
        _ = await round().run(sources: [source])
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testBlockedNAS() async throws {
        try disk.put("b/healthy.mov", "above.mov")
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let wrote = expectation(description: "healthy root saved")
        fake.beforeCallback = { wrote.fulfill() }
        let first = source.id
        let reader = SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            if folder.id == first { for await _ in stream {} }
            return try await folder.list(url)
        })
        let running = Task { await reader.run(sources: [source, other]) }
        await fulfillment(of: [wrote], timeout: 3)
        XCTAssertEqual(fake.writes, [["healthy.mov"]])
        gate.finish()
        _ = await running.value
    }

    func testTwoBusyRoots() async throws {
        for i in 0..<12 {
            try disk.put("a/alpha-\(i).mov", "above.mov")
            try disk.put("b/beta-\(i).mov", "above.mov")
        }
        let offline = SourceFolder(disk.root.appendingPathComponent("offline"))
        try disk.put("a/corrupt.jpg", "corrupt.heic")
        _ = try disk.directory("b/forbidden")
        let round = SyncRound(store: store, library: fake, encoder: encoder, listing: { source, url in
            if url.lastPathComponent == "forbidden" { throw POSIXError(.EACCES) }
            return try await source.list(url)
        })
        let result = await round.run(sources: [source, other, offline])
        XCTAssertEqual(result.imported, 24)
        XCTAssertEqual(result.issues.filter { $0.stage == .root }.count, 1)
        XCTAssertEqual(result.issues.filter { $0.stage == .directory }.count, 1)
        XCTAssertEqual(result.issues.filter { $0.stage == .read }.count, 1)
        XCTAssertEqual(result.processed, result.discovered)
        XCTAssertNotEqual(result.phase, .complete)
    }

    func testSameRoundDuplicate() async throws {
        try disk.put("a/first.jpg")
        try disk.put("a/second.jpg")
        let first = await round().run(sources: [source])
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertEqual(first.skipped, 1)
        XCTAssertEqual(first.imported, 1)
        fake.items.removeAll()
        _ = await round().run(sources: [source])
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testSkipDoesNotBecomeReceipt() async throws {
        fake.add("plain.jpg", id: "external")
        try disk.put("a/renamed.jpg")
        let first = await round().run(sources: [source])
        XCTAssertEqual(first.skipped, 1)
        fake.items.removeAll()
        _ = await round().run(sources: [source])
        XCTAssertEqual(fake.writes, [["renamed.jpg"]])
    }

    func testLateDiscoveryAfterDisable() async throws {
        let flag = Switch()
        try disk.put("a/late.mov", "above.mov")
        let scan = SyncRound(store: store, library: fake, encoder: encoder, allowed: flag.on) { folder, url in
            let page = try await folder.list(url)
            flag.off()
            return page
        }
        let result = await scan.run(sources: [source])
        XCTAssertEqual(result.phase, .paused)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testPhysicalReadRemainsOccupied() async throws {
        let timer = Switch()
        let reads = SourceReads(clock: { timer.on() ? 0 : 31 })
        let holder = AsyncStream<Void>.makeStream()
        let entered = expectation(description: "operation ended")
        let scan = SyncRound(store: store, library: fake, encoder: encoder, reads: reads, listing: { _, _ in
            timer.off()
            await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
                Task.detached {
                    for await _ in holder.stream {}
                    completion.resume()
                    entered.fulfill()
                }
            }
            return DirectoryPage()
        })
        let result = await scan.run(sources: [source])
        XCTAssertEqual(result.phase, .waiting)
        XCTAssertEqual(reads.occupied, 1)
        holder.continuation.finish()
        await fulfillment(of: [entered], timeout: 2)
    }

    func testCrossSourcePairAndInterruptedCatalog() async throws {
        try disk.put("a/photo.heic", "paired.heic")
        try disk.put("b/motion.mov", "paired.mov")
        fake.catalogFailure = SyncProblem("no permission")
        let interrupted = await round().run(sources: [source, other])
        XCTAssertEqual(interrupted.phase, .action)
        XCTAssertTrue(fake.writes.isEmpty)
        fake.catalogFailure = nil
        _ = await round().run(sources: [source, other])
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertTrue(fake.items.values.first?.asset.live == true)
    }

    func testModelUnavailableOnlyHoldsOrdinaryImages() async throws {
        try disk.put("a/new.jpg")
        try disk.put("a/x.heic", "paired.heic")
        try disk.put("a/x.mov", "paired.mov")
        try disk.put("b/normal.mov", "above.mov")
        let unavailable = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let result = await SyncRound(store: store, library: fake, encoder: unavailable).run(sources: [source, other])
        XCTAssertEqual(result.phase, .action)
        XCTAssertTrue(fake.writes.contains(["x.heic", "x.mov"]))
        XCTAssertTrue(fake.writes.contains(["normal.mov"]))
        XCTAssertFalse(fake.writes.contains(["new.jpg"]))
    }

    func testExistingNativeIsNotReopenedEveryRound() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let first = await round().run(sources: [source])
        XCTAssertEqual(first.skipped, 2)
        fake.reads = []
        let next = await round().run(sources: [source])
        XCTAssertEqual(next.skipped, 2)
        XCTAssertTrue(fake.reads.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testDisjointCatalogRequiresReviewBeforeAnyWrite() async throws {
        for n in 0..<8 { fake.add("above.mov", id: "anchor-\(n)") }
        _ = await round().run(sources: [source])
        fake.items.removeAll()
        fake.add("above.mov", id: "unrelated")
        try disk.put("a/new-video.mov", "above.mov")
        let changed = await round().run(sources: [source])
        XCTAssertEqual(changed.phase, .action)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRevocationDuringIndexStopsAllSubmissions() async throws {
        fake.add("paired.jpg", id: "library")
        fake.readFailure = LibraryUnavailable(errorDescription: "授权已撤销")
        try disk.put("a/camera.mov", "above.mov")
        let result = await round().run(sources: [source])
        XCTAssertEqual(result.phase, .action)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testVideoSourceNameSurvivesPhotosRenameInSameRound() async throws {
        fake.reportedName = "clock.mov"
        try disk.put("a/other.mov", "above.mov")
        try disk.put("a/nested/other.mov", "above.mov")

        let result = await round().run(sources: [source])
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.skipped, 1)
    }

    func testNextVideoInBatchSeesNameReturnedByPhotos() async throws {
        fake.reportedName = "clock.mov"
        try disk.put("a/other.mov", "above.mov")
        try disk.put("a/clock.mov", "above.mov")
        let scan = SyncRound(store: store, library: fake, encoder: encoder) { folder, url in
            var page = try await folder.list(url)
            // SourceScan consumes the last job first. Save other.mov before checking clock.mov.
            page.files.sort { $0.name < $1.name }
            return page
        }
        let result = await scan.run(sources: [source])
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.writes, [["other.mov"]])
    }

    func testVideoSourceAndLibraryNamesBothMatchAfterReopening() async throws {
        fake.reportedName = "clock.mov"
        try disk.put("a/Clock.mov", "above.mov")
        let first = await round().run(sources: [source])
        XCTAssertEqual(first.imported, 1)

        store = nil
        store = try Store(at: disk.database)
        fake.reportedName = nil
        try disk.put("b/Clock.mov", "above.mov")
        try disk.put("b/nested/clock.mov", "above.mov")
        try disk.put("b/another/CLOCK.mov", "above.mov")
        let result = await round().run(sources: [other])
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(fake.writes, [["Clock.mov"], ["CLOCK.mov"]])
    }

    func testVideoSourceNameDoesNotOverrideConflictingCaptureTimes() async throws {
        for (folder, second) in [(source!, Int64(10)), (other!, Int64(11))] {
            let url = try disk.put(folder.root.lastPathComponent + "/other.mov", "above.mov")
            let file = try SourceFile(folder: folder, url: url, kind: .video)
            try store.saveInfo(MediaInfo(kind: .video, second: second),
                               key: file.fileKey, part: .original, version: file.stamp)
        }
        fake.reportedName = "clock.mov"
        let first = await round().run(sources: [source])
        let second = await round().run(sources: [other])
        XCTAssertEqual(first.imported, 1)
        XCTAssertEqual(second.imported, 1)
        XCTAssertEqual(second.skipped, 0)
    }

    func testLongMoviesCompareMetadataWhenNamesCollide() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 11
        _ = await round().run(sources: [source])
        XCTAssertTrue(fake.reads.isEmpty)
        try disk.put("a/above.mov", "above.mov")
        _ = await round().run(sources: [source])
        XCTAssertEqual(fake.reads.map(\.id), ["long"])
        XCTAssertTrue(fake.writes.isEmpty)
        _ = await round().run(sources: [source])
        XCTAssertEqual(fake.reads.count, 1)
    }

    func testSubmissionCannotBypassBlockedSourceAfterDiscovery() async throws {
        let url = try disk.put("a/original.mov", "above.mov")
        let discovered = try await source.list(source.root)
        let input = try XCTUnwrap(discovered.files.first)
        let reads = SourceReads()
        let held = AsyncStream<Void>.makeStream()
        let blocked = expectation(description: "physical read held after discovery")
        let root = source.id
        let operation = Task {
            try await reads.perform(root) {
                blocked.fulfill()
                for await _ in held.stream {}
            }
        }
        await fulfillment(of: [blocked], timeout: 2)
        let scan = SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
        let request = Import(files: [input], video: Resource(url))
        _ = try? await scan.writer.create(request, allowed: { true })
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(reads.occupied, 1)
        held.continuation.finish()
        _ = try await operation.value
        _ = try await scan.writer.create(request, allowed: { true })
        XCTAssertEqual(fake.physicalWrites, 1)
    }
}
