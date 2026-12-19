import Combine
import Photos
import XCTest

extension XCTestCase {
    @MainActor
    func waitFor(_ controller: SyncController, _ condition: @escaping (ProgressSnapshot) -> Bool,
                 file: StaticString = #filePath, line: UInt = #line) async {
        let observed = expectation(description: "published sync status")
        let token = controller.$snapshot.first(where: condition).sink { _ in observed.fulfill() }
        await fulfillment(of: [observed], timeout: 5)
        token.cancel()
        XCTAssertTrue(condition(controller.snapshot), "\(controller.snapshot)", file: file, line: line)
    }
}

@MainActor
final class ControllerTests: SyncTestCase {
    private func controller(_ records: Store, now: @escaping () -> Date = Date.init,
                            timedOut: XCTestExpectation? = nil) throws -> SyncController {
        try SyncController(store: records, log: SyncLog(folder: disk.root), now: now, automatic: false) {
            [fake, encoder] folders, budget, permit, emit in
            let sync = SyncRound(store: records, library: fake, encoder: encoder, budget: budget, permit: permit,
                                 writeTimeout: timedOut == nil ? .seconds(60) : .milliseconds(300))
            let result = await sync.run(sources: folders, report: emit)
            if result.pending != nil { timedOut?.fulfill() }
            return result
        }
    }

    func testOnlyExplicitFullScanRetriesRejectedVideoAndClicksCoalesce() async throws {
        try disk.put("a/clip.mov", "above.mov")
        var date = Date()
        let sync = try controller(store, now: { date })
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(fake.physicalWrites, 1)
        for trigger in [Trigger.start, .timer, .wake, .recovered] {
            date.addTimeInterval(1801)
            sync.request(trigger)
            await waitFor(sync) { $0.round.stage == .idle }
            XCTAssertEqual(sync.snapshot.issues.items.map(\.diagnosticKey), ["videoPreviouslyRejected/3302"])
        }
        sync.pause()
        sync.resume()
        await waitFor(sync) { $0.round.stage == .idle }
        try sync.setBudget(4 << 30)
        await waitFor(sync) { $0.round.stage == .idle }
        try sync.setSources([other])
        await waitFor(sync) { $0.round.stage == .idle }
        try sync.setSources([other, source])
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.issues.items.map(\.diagnosticKey), ["videoPreviouslyRejected/3302"])
        XCTAssertEqual(fake.physicalWrites, 1)

        // Queue two button clicks and a recovery before the active scan gets the main actor back.
        sync.request(.recovered)
        sync.request(.manual)
        sync.request(.manual)
        sync.request(.recovered)
        await waitFor(sync) { $0.round.stage == .idle && $0.issues.items.first?.diagnosticKey == "videoRejected/3302" }
        XCTAssertEqual(fake.physicalWrites, 2)
        XCTAssertEqual(sync.snapshot.issues.items.map(\.diagnosticKey), ["videoRejected/3302"])

        fake.result = PhotoKitLibrary.failure(PHPhotosError(.notEnoughSpace))
        sync.request(.manual)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(fake.physicalWrites, 3)
        fake.result = nil
        sync.request(.recovered)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(fake.physicalWrites, 3)
        sync.request(.manual)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(fake.physicalWrites, 4)
        XCTAssertEqual(sync.snapshot.round.headline, "同步完成 · 新增 1 项")
        XCTAssertTrue(sync.snapshot.issues.items.isEmpty)
        sync.request(.manual)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.headline, "同步完成 · 无新增")
        XCTAssertEqual(fake.physicalWrites, 4)
    }

    func testManualVideoRetryCannotBypassAnUnknownWrite() async throws {
        try disk.put("a/movie.mov", "above.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        _ = await scan()
        fake.result = .unknown
        do {
            let sync = try controller(store)
            for _ in 0..<2 {
                sync.request(.manual)
                await waitFor(sync) { $0.round.stage == .idle }
                XCTAssertEqual(sync.snapshot.round.pending, .create)
                XCTAssertEqual(fake.physicalWrites, 2)
            }
        }
        try await restart()
        fake.add("above.mov", id: try XCTUnwrap(fake.lastPlaceholder))
        fake.result = nil
        let recovered = await scan()
        XCTAssertEqual(recovered.recovered, 1)
        XCTAssertEqual(recovered.targets, 0)
        XCTAssertEqual(recovered.headline, "同步完成 · 无新增")
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testPendingFocusedScanKeepsEarlierRejectionOutOfItsLog() async throws {
        try disk.put("a/clip.mov", "above.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        let sync = try controller(store)
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle }

        fake.result = .unknown
        try disk.put("new/photo.jpg")
        let added = SourceFolder(try disk.directory("new"))
        try sync.setSources(sync.sources + [added])
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.pending, .create)
        XCTAssertEqual(sync.snapshot.issues.items.map(\.diagnosticKey), ["videoRejected/3302"])
        XCTAssertEqual(fake.writes, [["clip.mov"], ["photo.jpg"]])

        // Round logs are written asynchronously after the user-visible result.
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let event = try? logEvents().first(where: { $0["trigger"] as? String == "added" }) {
                XCTAssertEqual(event["pending"] as? String, "create")
                XCTAssertEqual(event["reasons"] as? [String: Int], [:])
                XCTAssertEqual(event["errors"] as? [String: Int], [:])
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("No focused scan log entry")
    }

    func testLateVideoRejectionSettlesBeforeAutomaticFollowUp() async throws {
        try disk.put("a/late.mov", "above.mov")
        let timeout = expectation(description: "awaiting Photos")
        let sync = try controller(store, timedOut: timeout)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.didStart = { for await _ in gate.stream {} }
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        sync.request(.start)
        await fulfillment(of: [timeout], timeout: 3)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.pending, .create)
        gate.continuation.finish()
        await waitFor(sync) { $0.round.stage == .idle && $0.round.pending == nil && !$0.issues.items.isEmpty }
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertEqual(sync.snapshot.issues.items.map(\.diagnosticKey), ["videoPreviouslyRejected/3302"])
        let events = try logEvents().filter { $0["event"] as? String == "lateSettlement" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?["reason"] as? String, "videoRejected/3302")
    }

    func testCleanupRequiresOneExplicitClickEvenAfterLateCancellation() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        var date = Date()
        let timeout = expectation(description: "no system reply before deadline")
        let sync = try controller(store, now: { date }, timedOut: timeout)
        for reason in [Trigger.start, .manual, .timer, .wake, .recovered] {
            date.addTimeInterval(1801)
            sync.request(reason)
            await waitFor(sync) { $0.round.phase == .complete }
            XCTAssertEqual(sync.snapshot.round.cleanupCount, 1)
            XCTAssertTrue(fake.writes.isEmpty)
        }
        let selection = sync.snapshot.round.cleanup
        sync.pause()
        sync.clean(selection)
        XCTAssertFalse(sync.canClean)
        sync.resume()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertTrue(sync.canClean)
        XCTAssertTrue(fake.writes.isEmpty)

        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.didStart = { for await _ in gate.stream {} }
        fake.result = .rejected("private-reason")
        sync.clean(selection)
        sync.clean(selection)
        await waitFor(sync) { $0.round.pending == .removal }
        XCTAssertTrue(sync.snapshot.round.activity.contains("等待系统返回"))
        await fulfillment(of: [timeout], timeout: 3)
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertFalse(sync.canClean)
        gate.continuation.finish()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertTrue(sync.canClean)
        XCTAssertNotNil(sync.cleanupNotice)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 1)

        fake.result = nil
        fake.didStart = nil
        sync.clean(sync.snapshot.round.cleanup)
        await waitFor(sync) { $0.round.phase == .complete && $0.round.sources.first?.state == .finished && $0.round.cleanupCount == 0 }
        XCTAssertEqual(fake.deletedIDs, ["old"])
        XCTAssertEqual(fake.physicalWrites, 2)
        let events = try logEvents().filter { $0["event"] as? String == "lateSettlement" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?["operation"] as? String, "removal")
        XCTAssertEqual(events.first?["result"] as? String, "rejected")
    }

    func testEditedCleanupRequiresExplicitConfirmationOfTheCurrentSelection() async throws {
        let small = try smallerJPEG("plain.jpg")
        for id in ["edited", "plain"] {
            fake.add("plain.jpg", id: id)
            fake.items[id]?.files[.original] = small
        }
        fake.items["edited"]?.asset.edited = true
        try disk.put("a/larger.jpg")
        let stale = await scan().cleanup
        fake.items["edited"]?.asset.revision = "changed"
        let selection = await scan().cleanup
        XCTAssertEqual(Set(selection.flatMap(\.old).map(\.id)), ["plain", "edited"])
        XCTAssertNotEqual(stale, selection)
        var submitted = [[CleanupGroup]]()
        var confirmations = [Bool]()
        let sync = try SyncController(store: store, automatic: false) { _, _, permit, _ in
            if !permit.cleanup.isEmpty {
                submitted.append(permit.cleanup)
                confirmations.append(permit.confirmingEdits)
                return RoundResult(phase: .awaitingPhotos, stage: .idle, pending: .removal)
            }
            return RoundResult(phase: .complete, stage: .idle, cleanup: selection)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.cleanup == selection }

        sync.clean(selection)
        guard sync.canClean else { return XCTFail("Cleanup started without confirmation of the edit loss") }
        sync.clean(stale, confirmingEdits: true)
        XCTAssertTrue(sync.canClean)
        sync.pause()
        sync.clean(selection, confirmingEdits: true)
        sync.resume()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertTrue(submitted.isEmpty)

        sync.clean(selection, confirmingEdits: true)
        await waitFor(sync) { $0.round.pending == .removal }
        XCTAssertEqual(submitted, [selection])
        XCTAssertEqual(confirmations, [true])
    }

    func testAddingASourceScansOnlyItAndKeepsTheScheduledFullScan() async throws {
        var date = Date(timeIntervalSince1970: 1)
        var scans = [[String]]()
        let sync = try SyncController(store: store, now: { date }, automatic: false) { folders, _, _, _ in
            scans.append(folders.map(\.id))
            return RoundResult(phase: .complete, stage: .idle, checked: scans.count)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.checked == 1 }
        date.addTimeInterval(1700)
        let new = SourceFolder(try disk.directory("new"))
        try sync.setSources(sync.sources + [new])
        await waitFor(sync) { $0.round.checked == 2 }
        XCTAssertEqual(scans[1], [new.id])
        date.addTimeInterval(100)
        sync.request(.timer)
        await waitFor(sync) { $0.round.checked == 3 }
        XCTAssertEqual(scans.last, [source.id, other.id, new.id])
    }

    func testAddingFoldersKeepsOfflineNoticeAndManualScanStillChecksEverything() async throws {
        let missing = SourceFolder(disk.root.appendingPathComponent("offline"))
        try store.setSources([missing])
        let sync = try controller(store)
        sync.request(.start)
        await waitFor(sync) { $0.recoveryRoots == [missing.id] && $0.round.stage == .idle }
        try disk.put("a/new.jpg")
        try sync.setSources([missing, source])
        await waitFor(sync) { $0.round.stage == .idle && $0.round.imported == 1 }
        XCTAssertEqual(sync.snapshot.round.sources.map(\.sourceID), [source.id])
        XCTAssertEqual(sync.snapshot.round.sources.first?.imported, 1)
        XCTAssertEqual(sync.snapshot.round.sources.first?.skipped, 0)
        XCTAssertTrue(sync.snapshot.issues.items.isEmpty)
        XCTAssertEqual(sync.snapshot.sourceStatus(missing.id), "离线，等待恢复")
        XCTAssertEqual(sync.snapshot.recoveryRoots, [missing.id])
        _ = try disk.directory("offline")
        sync.request(.manual)
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertEqual(sync.snapshot.round.sources.map(\.sourceID), [missing.id, source.id])
        XCTAssertEqual(sync.snapshot.round.sources.last?.previous, 1)
        XCTAssertNil(sync.snapshot.sourceStatus(missing.id))
    }

    func testSequentialAdditionsDoNotDropOrRescanSources() async throws {
        let first = SourceFolder(try disk.directory("new"))
        let second = SourceFolder(try disk.directory("another"))
        let third = SourceFolder(try disk.directory("third"))
        var scans = [[String]]()
        let gate = AsyncStream<Void>.makeStream()
        let sync = try SyncController(store: store, automatic: false) { folders, _, _, _ in
            scans.append(folders.map(\.id))
            if scans.count == 1 { for await _ in gate.stream {} }
            return RoundResult(phase: .complete, stage: .idle, checked: scans.count)
        }
        try sync.setSources(sync.sources + [first])
        try sync.setSources(sync.sources + [second])
        try sync.setSources(sync.sources + [third])
        gate.continuation.finish()
        await waitFor(sync) { $0.round.checked == 2 }
        XCTAssertEqual(scans, [[first.id], [second.id, third.id]])
    }

    func testAddingDuringALongFullScanDoesNotRepeatThatFullScan() async throws {
        var date = Date(timeIntervalSince1970: 1)
        let gate = AsyncStream<Void>.makeStream()
        var scans = [[String]]()
        let sync = try SyncController(store: store, now: { date }) { folders, _, _, _ in
            scans.append(folders.map(\.id))
            if scans.count == 1 { for await _ in gate.stream {} }
            return RoundResult(phase: .complete, stage: .idle, checked: scans.count)
        }
        sync.request(.start)
        let added = SourceFolder(try disk.directory("new"))
        try sync.setSources(sync.sources + [added])
        date.addTimeInterval(1920)
        gate.continuation.finish()
        await waitFor(sync) { $0.round.checked >= 2 }
        XCTAssertEqual(scans, [[source.id, other.id], [added.id]])
    }

    func testDueFullScanTakesPriorityOverPendingAdditions() async throws {
        var date = Date(timeIntervalSince1970: 1)
        let gate = AsyncStream<Void>.makeStream()
        let first = SourceFolder(try disk.directory("new"))
        let second = SourceFolder(try disk.directory("another"))
        var scans = [[String]]()
        let sync = try SyncController(store: store, now: { date }) { folders, _, _, _ in
            scans.append(folders.map(\.id))
            if scans.count == 2 { for await _ in gate.stream {} }
            return RoundResult(phase: .complete, stage: .idle, checked: scans.count)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.checked == 1 }
        date.addTimeInterval(1799)
        try sync.setSources(sync.sources + [first])
        try sync.setSources(sync.sources + [second])
        date.addTimeInterval(1)
        gate.continuation.finish()

        await waitFor(sync) { $0.round.checked >= 3 }
        XCTAssertEqual(scans, [[source.id, other.id], [first.id], [source.id, other.id, first.id, second.id]])
    }

    func testFocusedScanDoesNotClearAnUnrelatedReadFailure() async throws {
        let damaged = try disk.put("a/broken.heic", "corrupt.heic")
        let sync = try controller(store)
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.headline, "本轮已结束")
        let previous = sync.snapshot.issues.items
        XCTAssertEqual(previous.first?.code, .invalidMedia)
        let added = SourceFolder(try disk.directory("new"))
        try disk.put("new/photo.jpg")
        try sync.setSources(sync.sources + [added])
        await waitFor(sync) { $0.round.stage == .idle && $0.round.imported == 1 }
        XCTAssertEqual(sync.snapshot.round.processed, 1)
        XCTAssertEqual(sync.snapshot.issues.items, previous)
        XCTAssertEqual(sync.snapshot.round.headline, "同步完成 · 新增 1 项")
        XCTAssertEqual(sync.snapshot.sourceStatus(source.id), "1 项文件问题")
        try FileManager.default.removeItem(at: damaged)
        sync.request(.manual)
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertTrue(sync.snapshot.issues.items.isEmpty)
    }

    func testDisablingSourceWhilePausedClearsOnlyItsOwnLimit() async throws {
        fake.add("paired.jpg", id: "library")
        try disk.put("a/large.jpg")
        let sync = try SyncController(store: store, automatic: false) { [fake, encoder, store] folders, _, permit, emit in
            await SyncRound(store: store, library: fake, encoder: encoder, budget: 1, permit: permit)
                .run(sources: folders, report: emit)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.limited, 2)
        sync.pause()
        var disabled = try XCTUnwrap(source)
        disabled.enabled = false
        try sync.setSources([disabled, other])
        XCTAssertNil(sync.snapshot.sourceStatus(source.id))
        XCTAssertEqual(sync.snapshot.limited, 1)
    }

    func testAddingASourcePreservesConflictsInExistingSources() async throws {
        try disk.put("a/still.jpg", "paired.jpg")
        try disk.put("a/first.mov", "paired.mov")
        try disk.put("a/second.mov", "paired.mov")
        let sync = try controller(store)
        sync.request(.start)
        await waitFor(sync) { $0.round.phase == .partial && $0.conflicts == 1 }
        let added = SourceFolder(try disk.directory("new"))
        try sync.setSources(sync.sources + [added])
        await waitFor(sync) { $0.round.stage == .idle && $0.round.sources.first?.sourceID == added.id }
        XCTAssertEqual(sync.snapshot.conflicts, 1)
        XCTAssertEqual(sync.snapshot.round.headline, "同步完成 · 无新增")
        XCTAssertNotNil(sync.snapshot.sourceStatus(source.id))
        XCTAssertNil(sync.snapshot.sourceStatus(added.id))
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOfflineNewFolderWaitsOnlyIfEveryEnabledSourceIsKnownOffline() async throws {
        let missing = SourceFolder(disk.root.appendingPathComponent("missing"))
        let added = SourceFolder(disk.root.appendingPathComponent("also-missing"))
        let disabled = SourceFolder(other.root, enabled: false)
        for existing in [try XCTUnwrap(source), missing] {
            try store.setSources([existing, disabled])
            let sync = try controller(store)
            sync.request(.start)
            await waitFor(sync) { $0.round.stage == .idle }
            try sync.setSources(sync.sources + [added])
            await waitFor(sync) { $0.round.stage == .idle }
            XCTAssertEqual(sync.snapshot.round.sources.map(\.sourceID), [added.id])
            XCTAssertEqual(sync.snapshot.round.headline, existing == missing ? "等待来源恢复" : "本轮已结束")
            XCTAssertEqual(sync.snapshot.recoveryRoots.count, existing == missing ? 2 : 1)
        }
    }

    func testDisabledOfflineSourceIsForgottenWhilePaused() async throws {
        let absent = SourceFolder(disk.root.appendingPathComponent("missing"))
        try store.setSources([absent])
        let sync = try controller(store)
        sync.request(.start)
        await waitFor(sync) { $0.round.phase == .offline }
        XCTAssertTrue(sync.snapshot.issues.items.isEmpty)
        sync.pause()
        try sync.setSources([SourceFolder(absent.root, enabled: false)])
        XCTAssertTrue(sync.snapshot.recoveryRoots.isEmpty)
        XCTAssertNil(sync.snapshot.sourceStatus(absent.id))
        sync.resume()
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.phase, .action)
    }

    func testLateOfflineScanCannotRestoreAnIssueForARemovedSource() async throws {
        let absent = SourceFolder(disk.root.appendingPathComponent("missing"))
        try store.setSources([absent])
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let started = expectation(description: "source check in flight")
        let sync = try SyncController(store: store, automatic: false) { folders, _, _, _ in
            if folders.contains(where: { $0.id == absent.id }) {
                started.fulfill()
                for await _ in gate.stream {}
                return RoundResult(phase: .offline, stage: .idle,
                                   sources: [SourceProgress(sourceID: absent.id, state: .offline)])
            }
            return RoundResult(phase: .complete, stage: .idle)
        }
        sync.request(.start)
        await fulfillment(of: [started], timeout: 3)
        try sync.setSources([source])
        gate.continuation.finish()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertTrue(sync.snapshot.recoveryRoots.isEmpty)
        XCTAssertNil(sync.snapshot.sourceStatus(absent.id))
    }

    func testScheduleAndWakeCoalesceOverlappingRequests() async throws {
        var date = Date(timeIntervalSince1970: 1)
        var started = 0
        let gate = AsyncStream<Void>.makeStream()
        let sync = try SyncController(store: store, now: { date }) { _, _, _, _ in
            started += 1
            if started == 1 { for await _ in gate.stream {} }
            return RoundResult(phase: .complete, stage: .idle, checked: started)
        }
        for reason in [Trigger.start, .timer, .manual, .manual] { sync.request(reason) }
        gate.continuation.finish()
        await waitFor(sync) { $0.round.checked == 2 }
        date.addTimeInterval(1799)
        sync.request(.timer)
        XCTAssertEqual(sync.snapshot.round.phase, .complete)
        date.addTimeInterval(1)
        sync.request(.timer)
        await waitFor(sync) { $0.round.checked == 3 }
        date.addTimeInterval(10800)
        sync.request(.wake)
        sync.request(.wake)
        await waitFor(sync) { $0.round.checked == 4 }
        XCTAssertEqual(started, 4)
    }

    func testMidScanDisconnectionIsPublishedWhileAnotherRootIsReading() async throws {
        let first = source.id, second = other.id
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let sync = try SyncController(store: store, automatic: false) { _, _, _, emit in
            var state = RoundResult(phase: .syncing, stage: .sources, sources: [
                SourceProgress(sourceID: first, state: .reading), SourceProgress(sourceID: second, state: .reading)
            ])
            emit(state)
            state.sources[0].state = .offline
            emit(state)
            for await _ in gate.stream {}
            state.stage = .idle
            state.phase = .partial
            return state
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .sources && $0.sourceStatus(first) == "离线，等待恢复" }
        XCTAssertTrue(sync.snapshot.issues.items.isEmpty)
        gate.continuation.finish()
        await waitFor(sync) { $0.round.phase == .partial }
    }

    func testManualRescanClearsOnlyTheRecoveredRootBeforeOtherSourcesFinish() async throws {
        let first = source.id, second = other.id
        let records = try XCTUnwrap(store)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var recovered = false
        let sync = try SyncController(store: store, automatic: false) { [fake, encoder] folders, _, permit, emit in
            let online = recovered
            let round = SyncRound(store: records, library: fake, encoder: encoder, permit: permit, listing: { folder, url in
                guard online else { throw POSIXError(.ENOENT) }
                if folder.id == second {
                    for await _ in gate.stream {}
                    throw POSIXError(.ETIMEDOUT)
                }
                return try await folder.list(url)
            })
            return await round.run(sources: folders, report: emit)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle && $0.recoveryRoots.count == 2 }
        XCTAssertEqual(sync.snapshot.round.headline, "等待来源恢复")
        recovered = true
        sync.request(.manual)
        await waitFor(sync) { $0.round.stage == .sources && $0.sourceStatus(first) == nil }
        XCTAssertNotNil(sync.snapshot.sourceStatus(second))
        gate.continuation.finish()
        await waitFor(sync) { $0.round.stage == .idle }
        XCTAssertEqual(sync.snapshot.round.headline, "本轮已结束")
        XCTAssertNil(sync.snapshot.sourceStatus(first))
        XCTAssertEqual(sync.snapshot.issues.items.map(\.stage), [.stalled])
    }

    func testRecoveredDirectoryClearsNoticeWhileEntryAttributesAreStillPending() async throws {
        let folder = SourceFolder(disk.root.appendingPathComponent("offline", isDirectory: true))
        try store.setSources([folder])
        let records = try XCTUnwrap(store)
        let lookup = expectation(description: "entry attributes requested")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let sync = try SyncController(store: records, automatic: false) { [fake, encoder] folders, _, permit, emit in
            let round = SyncRound(store: records, library: fake, encoder: encoder, permit: permit,
                                  readEntries: { folder, urls, reads in
                lookup.fulfill()
                for await _ in gate.stream {}
                return try await folder.describeEntries(urls, reads: reads)
            })
            return await round.run(sources: folders, report: emit)
        }

        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle && $0.recoveryRoots == [folder.id] }
        XCTAssertEqual(sync.snapshot.round.headline, "等待来源恢复")
        try disk.put("offline/recovered.mov", "above.mov")
        sync.request(.manual)
        await fulfillment(of: [lookup], timeout: 3)
        await waitFor(sync) { $0.round.stage == .sources && $0.sourceStatus(folder.id) == nil }
        XCTAssertTrue(fake.writes.isEmpty)

        gate.continuation.finish()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertEqual(fake.writes, [["recovered.mov"]])
        XCTAssertEqual(fake.catalogs, 2)
    }

    func testOnlyARecoveredOfflineRootStartsAnEarlyScan() async throws {
        let absent = SourceFolder(disk.root.appendingPathComponent("absent", isDirectory: true))
        try store.setSources([source, absent])
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let stalled = source.id
        let records = try XCTUnwrap(store)
        var date = Date()
        let sync = try SyncController(store: store, now: { date }) { [fake, encoder] folders, _, permit, emit in
            if fake.catalogs > 0 { for await _ in gate.stream {} }
            let round = SyncRound(store: records, library: fake, encoder: encoder, permit: permit, listing: { folder, url in
                if folder.id == stalled { throw POSIXError(.ETIMEDOUT) }
                return try await folder.list(url)
            })
            let state = await round.run(sources: folders, report: emit)
            // Finish one second before the regular due date, then keep the clock fixed.
            date.addTimeInterval(1799)
            return state
        }
        defer { sync.pause() }
        sync.request(.start)
        await waitFor(sync) { $0.round.stage == .idle && $0.round.sources.map(\.state) == [.stalled, .offline] }
        XCTAssertEqual(sync.snapshot.round.phase, .partial)
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(fake.catalogs, 1, "A readable root with a timeout must not keep restarting sync")
        try disk.put("absent/recovered.mov", "above.mov")
        await waitFor(sync) { $0.round.phase == .preparing }
        XCTAssertNil(sync.snapshot.sourceStatus(absent.id))
        XCTAssertNotNil(sync.snapshot.sourceStatus(stalled))
        gate.continuation.finish()
        await waitFor(sync) { $0.round.stage == .idle && $0.round.sources.map(\.state) == [.stalled, .finished] }
        XCTAssertEqual(sync.snapshot.round.phase, .partial)
        XCTAssertEqual(fake.writes, [["recovered.mov"]])
        XCTAssertEqual(fake.catalogs, 2)
    }

    func testPauseDuringSavePreservesReceiptOnResume() async throws {
        try disk.put("a/capture.mov", "above.mov")
        let submission = expectation(description: "physical write began")
        let gate = AsyncStream<Void>.makeStream()
        fake.didStart = {
            submission.fulfill()
            for await _ in gate.stream {}
        }
        let sync = try controller(store)
        sync.request(.start)
        await fulfillment(of: [submission], timeout: 3)
        sync.pause()
        sync.request(.manual)
        XCTAssertEqual(sync.snapshot.round.phase, .paused)
        gate.continuation.finish()
        sync.resume()
        await waitFor(sync) { $0.round.phase == .complete }
        XCTAssertEqual(sync.snapshot.round.sources.first?.previous, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testFirstActivationEnablesGalleryOnlyPairingAndPersistsBudget() async throws {
        let fresh = try Store(at: disk.root.appendingPathComponent("first.sqlite"))
        fake.add("paired.heic", id: "one")
        fake.add("paired.mov", id: "two")
        let sync = try controller(fresh)
        sync.request(.start)
        await waitFor(sync) { $0.round.phase == .action }
        sync.pause()
        try sync.setSources([source])
        try sync.setSources([])
        try sync.setBudget(512 << 20)
        XCTAssertTrue(fake.writes.isEmpty)
        sync.resume()
        await waitFor(sync) { $0.round.cleanupCount == 2 }
        XCTAssertEqual(fake.items.count, 3)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        XCTAssertEqual(try controller(fresh).budget, 512 << 20)
    }

    func testIdle() async throws {
        var count = 0
        let sync = try SyncController(store: store) { _, _, _, _ in
            count += 1
            return RoundResult(phase: .complete, stage: .idle)
        }
        sync.request(.start)
        await waitFor(sync) { $0.round.phase == .complete }
        if ProcessInfo.processInfo.environment["PHOTOSYNC_MEASURE_IDLE"] == "1" {
            let cpu = clock()
            try await Task.sleep(for: .seconds(60))
            print("idle 60s CPU seconds \(Double(clock() - cpu) / Double(CLOCKS_PER_SEC)), rounds \(count - 1)")
        }
        XCTAssertEqual(count, 1)
    }

    private func logEvents() throws -> [[String: Any]] {
        let log = try String(contentsOf: disk.root.appendingPathComponent("sync.jsonl"), encoding: .utf8)
        for secret in ["private-reason", "/private/photo", "credentials"] { XCTAssertFalse(log.contains(secret)) }
        return try log.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func testDiagnosticLogReportsCountsWithoutPathsOrReasons() throws {
        var snapshot = RoundResult()
        snapshot.record(Issue(stage: .read, path: "/private/photo", reason: "credentials"))
        let underlying = NSError(domain: NSOSStatusErrorDomain, code: -17377)
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                            userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: "private-reason"])
        let video = Issue(stage: .read, path: "/private/photo", error: error)
        XCTAssertTrue(video.reason.contains("视频"))
        XCTAssertTrue(video.reason.contains("-11800"))
        XCTAssertTrue(video.reason.contains("-17377"))
        snapshot.record(video)
        snapshot.waitForWrite(.removal)
        try SyncLog(folder: disk.root).append(snapshot, round: "abc", elapsed: 2)
        let event = try XCTUnwrap(logEvents().first)
        XCTAssertEqual(event["round"] as? String, "abc")
        XCTAssertEqual(event["pending"] as? String, "removal")
        let reasons = try XCTUnwrap(event["reasons"] as? [String: Int])
        XCTAssertEqual(reasons["videoRead/-11800/-17377"], 1)
    }
}
