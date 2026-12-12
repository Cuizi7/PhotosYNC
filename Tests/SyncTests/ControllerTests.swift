import XCTest

@MainActor
final class ControllerTests: XCTestCase {
    func testScheduleAndWake() async throws {
        let disk = try FixtureDirectory()
        let store = try Store(at: disk.database)
        var date = Date(timeIntervalSince1970: 1)
        var started = 0
        let gate = AsyncStream<Void>.makeStream()
        let controller = try SyncController(store: store, now: { date }) { _, _, _, _ in
            started += 1
            if started == 1 { for await _ in gate.stream {} }
            return ProgressSnapshot(phase: .complete, stage: .idle)
        }
        controller.request(.start)
        controller.request(.timer)
        controller.request(.manual)
        controller.request(.manual)
        XCTAssertTrue(controller.queued)
        gate.continuation.finish()
        await controller.active?.value
        await controller.active?.value
        XCTAssertEqual(started, 2)
        date.addTimeInterval(1799)
        controller.request(.timer)
        XCTAssertEqual(started, 2)
        date.addTimeInterval(1)
        controller.request(.timer)
        await controller.active?.value
        XCTAssertEqual(started, 3)
        date.addTimeInterval(10800)
        controller.request(.wake)
        controller.request(.wake)
        await controller.active?.value
        XCTAssertEqual(started, 4)
    }

    func testPauseDuringSave() async throws {
        let disk = try FixtureDirectory()
        let store = try Store(at: disk.database)
        let source = SourceFolder(try disk.directory("src"))
        let file = try disk.put("src/capture.mov", "above.mov")
        let input = try SourceFile(folder: source, url: file, kind: .video)
        try store.setSources([source])
        let fake = FakeLibrary()
        let submission = expectation(description: "physical write began")
        let gate = AsyncStream<Void>.makeStream()
        fake.didStart = {
            submission.fulfill()
            for await _ in gate.stream {}
        }
        let controller = try SyncController(store: store) { folders, budget, permit, report in
            let sync = SyncRound(store: store, library: fake, encoder: VisualEncoder(modelURL: Fixtures.model),
                                 budget: budget, allowed: permit.allowed)
            return await sync.run(sources: folders, report: report)
        }
        controller.request(.start)
        await fulfillment(of: [submission], timeout: 3)
        controller.pause()
        gate.continuation.finish()
        await controller.active?.value
        XCTAssertEqual(controller.snapshot.phase, .paused)
        XCTAssertEqual(try store.success(input), "created-0")
        controller.request(.manual)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testFirstSourceAndOfflineCleanup() async throws {
        let disk = try FixtureDirectory()
        let store = try Store(at: disk.database)
        let fake = FakeLibrary()
        fake.add("paired.heic", id: "one")
        fake.add("paired.mov", id: "two")
        let encoder = VisualEncoder(modelURL: Fixtures.model)
        let controller = try SyncController(store: store) { sources, budget, permit, emit in
            let round = SyncRound(store: store, library: fake, encoder: encoder, budget: budget, allowed: permit.allowed)
            return await round.run(sources: sources, report: emit)
        }
        controller.request(.start)
        await controller.active?.value
        XCTAssertEqual(fake.physicalWrites, 0)
        controller.pause()
        try controller.setSources([SourceFolder(try disk.directory("source"))])
        try controller.setSources([])
        XCTAssertEqual(fake.physicalWrites, 0)
        controller.resume()
        await controller.active?.value
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertEqual(fake.deletedIDs.count, 2)
        try controller.setBudget(512 << 20)
        await controller.active?.value
        let fresh = try SyncController(store: store, run: controller.run)
        XCTAssertEqual(fresh.budget, 512 << 20)
    }

    func testIdle() async throws {
        let disk = try FixtureDirectory()
        var count = 0
        let controller = try SyncController(store: Store(at: disk.database)) { _, _, _, _ in
            count += 1
            return ProgressSnapshot(phase: .complete, stage: .idle)
        }
        controller.request(.start)
        await controller.active?.value
        XCTAssertEqual(count, 1)
        let realTime = ProcessInfo.processInfo.environment["PHOTOSYNC_MEASURE_IDLE"] == "1"
        if realTime {
            let cpu = clock()
            try await Task.sleep(for: .seconds(60))
            print("idle 60s CPU seconds \(Double(clock() - cpu) / Double(CLOCKS_PER_SEC)), rounds \(count - 1)")
        }
        XCTAssertEqual(count, 1)
        XCTAssertNil(controller.active)
    }

    func testDiagnostics() async throws {
        let disk = try FixtureDirectory()
        let log = SyncLog(folder: disk.root)
        var snapshot = ProgressSnapshot()
        snapshot.issues = [.init(stage: .read, path: "/private/photo", reason: "credentials")]
        try log.append(snapshot, round: "abc", elapsed: 2)
        let data = try String(contentsOf: disk.root.appendingPathComponent("sync.jsonl"), encoding: .utf8)
        XCTAssertTrue(data.contains("abc"))
        XCTAssertFalse(data.contains("credentials"))
        XCTAssertFalse(data.contains("/private/photo"))
    }
}
