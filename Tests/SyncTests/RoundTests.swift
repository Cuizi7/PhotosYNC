import AppKit
import XCTest

final class RoundTests: SyncTestCase {
    func testLosingTheRootDuringVideoComparisonEnablesRecoveryProbes() async throws {
        fake.add("above.mov", id: "existing")
        try disk.put("a/same.mov", "above.mov")
        let disconnected = disk.root.appendingPathComponent("unmounted")
        let sync = SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            let page = try await folder.list(url)
            try FileManager.default.moveItem(at: folder.root, to: disconnected)
            return page
        })
        let result = await sync.run(sources: [source])
        XCTAssertEqual(ProgressSnapshot(result).recoveryRoots, [source.id])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testExcludedFormatsNeverReachPhotosEvenWithAnAllowedSuffix() async throws {
        for ext in ["TIF", "tiff", "psd", "DNG", "ARW", "cr3"] { try disk.put("a/same." + ext) }
        let jpeg = source.root.appendingPathComponent("same.jpg")
        try FileManager.default.copyItem(at: Fixtures.samples.appendingPathComponent("images/cc-06-1-tone.jpg"), to: jpeg)
        try disk.put("a/live.heic", "paired.heic")
        try disk.put("a/live.mov", "paired.mov")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: Fixtures.original("plain.jpg"))))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        try tiff.write(to: source.root.appendingPathComponent("renamed.jpg"))
        for pass in 0...1 {
            let result = await scan()
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertEqual(result.imported, pass == 0 ? 3 : 0)
            XCTAssertEqual(fake.writes.flatMap { $0 }.sorted(), ["live.heic", "live.mov", "same.jpg"])
        }
    }

    func testProgressPrecedesFirstImportAndDeletionDoesNotReimport() async throws {
        fake.add("above.mov", id: "anchor")
        try disk.put("a/x.heic", "paired.heic")
        try disk.put("a/end.mov", "paired.mov")
        var indexed = false
        let result = await scan { snapshot in
            if snapshot.stage == .library {
                XCTAssertTrue(self.fake.writes.isEmpty)
                if snapshot.checked == 1 && snapshot.total == 1 { indexed = true }
            }
        }
        XCTAssertTrue(indexed)
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(fake.writes, [["x.heic", "end.mov"]])
        let target = try XCTUnwrap(fake.items.values.first { $0.asset.live })
        fake.items[target.asset.id] = nil
        try store.setSources([])
        try store.setSources([source])
        try await restart()
        let next = await scan(try store.sources())
        XCTAssertEqual(next.imported, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testOneBlockedRootCannotDelayAHealthyRoot() async throws {
        try disk.put("b/healthy.mov", "above.mov")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let wrote = expectation(description: "healthy root saved while the other root waits")
        fake.beforeCallback = { wrote.fulfill() }
        let first = source.id
        let run = SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            if folder.id == first { for await _ in gate.stream {} }
            return try await folder.list(url)
        })
        let running = Task { await run.run(sources: [source, other]) }
        await fulfillment(of: [wrote], timeout: 3)
        gate.continuation.finish()
        let report = await running.value
        XCTAssertEqual(fake.writes, [["healthy.mov"]])
        XCTAssertEqual(report.sources.map(\.processed), [0, 1])
    }

    // Keep files distinct in tests whose contract requires independent writes.
    private func distinctMovie(_ path: String, marker: UInt8) throws -> URL {
        let url = try disk.put(path, "above.mov")
        try (Data(contentsOf: url) + Data([marker])).write(to: url)
        return url
    }

    func testMissingSourceIsAStateAndDoesNotCreateDiagnostics() async throws {
        let missing = SourceFolder(disk.root.appendingPathComponent("not-mounted/share"))
        let result = await scan([missing])
        XCTAssertEqual(result.phase, .offline)
        XCTAssertEqual(result.sources.map(\.state), [.offline])
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(ProgressSnapshot(result).recoveryRoots, [missing.id])
        try SyncLog(folder: disk.root).append(result, round: "offline", elapsed: 1)
        let data = try Data(contentsOf: disk.root.appendingPathComponent("sync.jsonl"))
        let log = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(log["sources"] as? [[String: Any]])
        XCTAssertEqual(rows.first?["state"] as? String, "offline")
        XCTAssertEqual(rows.first?["reasons"] as? [String: Int], [:])
        XCTAssertEqual(log["errors"] as? [String: Int], [:])
        XCTAssertEqual(log["reasons"] as? [String: Int], [:])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(missing.id))
    }

    func testDeniedSourceIsAnIssueAndMissingSiblingIsNot() async throws {
        let result = await SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, _ in
            if folder.id == self.source.id { throw POSIXError(.EACCES) }
            throw CocoaError(.fileReadNoSuchFile)
        }).run(sources: [source, other])
        XCTAssertEqual(result.phase, .partial)
        XCTAssertEqual(result.issues.map(\.sourceID), [source.id])
        XCTAssertEqual(ProgressSnapshot(result).recoveryRoots, [other.id])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRootLossChildFailureAndBadFileAreReportedSeparately() async throws {
        for i in 0..<12 {
            _ = try distinctMovie("a/alpha-\(i).mov", marker: UInt8(i))
            _ = try distinctMovie("b/beta-\(i).mov", marker: UInt8(i + 12))
        }
        let offline = SourceFolder(disk.root.appendingPathComponent("offline"))
        try disk.put("a/corrupt.jpg", "corrupt.heic")
        _ = try disk.directory("b/forbidden")
        let run = SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            if url.lastPathComponent == "forbidden" { throw POSIXError(.EACCES) }
            return try await folder.list(url)
        })
        let result = await run.run(sources: [source, other, offline])
        XCTAssertEqual(result.imported, 24)
        XCTAssertEqual(Set(result.issues.map(\.stage)), [.directory, .read])
        XCTAssertEqual(result.sources.map(\.state), [.finished, .finished, .offline])
        XCTAssertEqual(result.processed, result.discovered)
        XCTAssertEqual(result.phase, .partial)
    }

    func testSystemDirectoryTimeoutDoesNotClaimThatTheRootIsOffline() async throws {
        let round = SyncRound(store: store, library: fake, encoder: encoder, listing: { _, _ in
            throw POSIXError(.ETIMEDOUT)
        })
        let snapshot = await round.run(sources: [source])
        XCTAssertEqual(snapshot.sources.first?.state, .stalled)
        XCTAssertEqual(snapshot.headline, "本轮已结束")
        XCTAssertEqual(snapshot.issues.map(\.code), [.sourceTimeout])
        XCTAssertEqual(snapshot.issues.map(\.stage), [.stalled])
    }

    func testPreciseRetryAllowsSlowFirstTrackButRestoresTheNormalDeadline() async throws {
        let url = try disk.put("a/video.mov", "above.mov")
        let file = try SourceFile(folder: source, url: url, kind: .video)
        let lock = NSLock()
        var seconds = 0.0
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } })
        try await reads.perform(file, for: .metadata) { progress in
            lock.withLock { seconds += 1 }
            reads.beginPreciseTiming(file)
            lock.withLock { seconds += 56 }
            try await Task.sleep(for: .milliseconds(400))
            progress()
        }
        do {
            try await reads.perform(file, for: .metadata) { progress in
                reads.beginPreciseTiming(file)
                progress()
                lock.withLock { seconds += 31 }
                try await Task.sleep(for: .seconds(1))
            }
            XCTFail("Stalled metadata after the first track must time out")
        } catch let failure as SyncProblem {
            XCTAssertEqual(failure.code, .fileTimeout)
        }
    }

    func testPreciseRetryStillTimesOutAtTwoMinutes() async throws {
        let url = try disk.put("a/video.mov", "above.mov")
        let file = try SourceFile(folder: source, url: url, kind: .video)
        let lock = NSLock()
        var seconds = 0.0
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } })
        do {
            try await reads.perform(file, for: .metadata) { _ in
                reads.beginPreciseTiming(file)
                lock.withLock { seconds += 120 }
                try await Task.sleep(for: .seconds(1))
            }
            XCTFail("A stuck retry must not keep the round waiting")
        } catch let failure as SyncProblem {
            XCTAssertEqual(failure.code, .fileTimeout)
            XCTAssertTrue(failure.localizedDescription.contains("120"))
        }
    }

    func testReadTimeoutIsNotOfflineAndDoesNotStartASecondPhysicalRead() async throws {
        let url = try disk.put("a/original.mov", "above.mov")
        let file = try SourceFile(folder: source, url: url, kind: .video)
        let lock = NSLock()
        var seconds = 0.0
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } })
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let ended = expectation(description: "physical read returned")
        let blocked = SyncRound(store: store, library: fake, encoder: encoder, reads: reads, listing: { _, _ in
            lock.withLock { seconds = 40 }
            await withCheckedContinuation { continuation in
                Task.detached {
                    for await _ in gate.stream {}
                    continuation.resume()
                    ended.fulfill()
                }
            }
            return DirectoryPage()
        })
        let result = await blocked.run(sources: [source])
        XCTAssertEqual(result.issues.map(\.code), [.sourceTimeout])
        let again = SyncRound(store: store, library: fake, encoder: encoder, reads: reads, listing: { _, _ in
            XCTFail("A timed-out physical read still owns this root")
            return DirectoryPage()
        })
        let busy = await again.run(sources: [source])
        XCTAssertEqual(busy.issues.map(\.code), [.sourceBusy])
        XCTAssertEqual(busy.sources.first?.state, .stalled)
        let writer = LibraryWriter(store, fake, reads: reads)
        do {
            _ = try await writer.create(Import(files: [file], video: Resource(url)), allowed: { true })
            XCTFail("A previously discovered file still needs admission before submission")
        } catch let failure as SyncProblem {
            XCTAssertEqual(failure.code, .sourceBusy)
        }
        XCTAssertTrue(fake.writes.isEmpty)
        gate.continuation.finish()
        await fulfillment(of: [ended], timeout: 2)
    }

    func testUnchangedReadFailureBacksOffAndAReplacementCanRunImmediately() async throws {
        let path = try disk.put("a/damaged.jpg", "corrupt.heic")
        var now = ContinuousClock.now
        let reads = SourceReads(retryNow: { now })
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        let broken = await run()
        XCTAssertEqual(broken.issues.first?.code, .invalidMedia)
        now += .seconds(60)
        try disk.put("a/still-healthy.mov", "above.mov")
        let deferred = await run()
        XCTAssertEqual(deferred.issues.first?.code, .fileBackoff)
        XCTAssertEqual(deferred.imported, 1)
        XCTAssertEqual(deferred.sources.first?.state, .finished)
        now += .seconds(1800)
        let retry = await run()
        XCTAssertEqual(retry.issues.first?.code, .invalidMedia)
        now += .seconds(1800)
        let longer = await run()
        XCTAssertEqual(longer.issues.first?.code, .fileBackoff)
        try Data(contentsOf: Fixtures.original("plain.jpg")).write(to: path, options: .atomic)
        let fixed = await run()
        XCTAssertEqual(fixed.phase, .complete)
        XCTAssertEqual(fixed.imported, 1)
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testOutageDuringEnumerationPreservesTheSameFilesEarlierRetryDeadline() async throws {
        try disk.put("a/broken.jpg", "corrupt.heic")
        var now = ContinuousClock.now
        let reads = SourceReads(retryNow: { now })
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        let initial = await run()
        XCTAssertEqual(initial.issues.map(\.code), [.invalidMedia])

        now += .seconds(60)
        let offline = disk.root.appendingPathComponent("gone")
        let interrupted = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads,
                                          readEntries: { folder, entries, reads in
            try FileManager.default.moveItem(at: folder.root, to: offline)
            return try await folder.describeEntries(entries, reads: reads)
        }).run(sources: [source])
        XCTAssertEqual(interrupted.phase, .offline)
        XCTAssertTrue(interrupted.issues.isEmpty)
        try FileManager.default.moveItem(at: offline, to: source.root)
        now += .seconds(240)
        let early = await run()
        XCTAssertEqual(early.issues.map(\.code), [.fileBackoff])
        now += .seconds(1500)
        let due = await run()
        XCTAssertEqual(due.issues.map(\.code), [.invalidMedia])
    }

    func testRetryDeadlineIncludesSleepButReadTimeoutDoesNot() async throws {
        try disk.put("a/broken.jpg", "corrupt.heic")
        var elapsed = ContinuousClock.now
        let reads = SourceReads(awakeNow: { 0 }, retryNow: { elapsed })
        func scanIssue() async -> Issue.Code? {
            let result = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
                .run(sources: [source])
            return result.issues.first?.code
        }
        let initial = await scanIssue()
        XCTAssertEqual(initial, .invalidMedia)
        for minutes in [30, 60, 120, 240, 240] {
            elapsed += .seconds(minutes * 60 - 1)
            let before = await scanIssue()
            XCTAssertEqual(before, .fileBackoff)
            elapsed += .seconds(1)
            let due = await scanIssue()
            XCTAssertEqual(due, .invalidMedia)
        }

        let file = try SourceFile(folder: source, url: disk.put("a/awake.jpg"), kind: .photo)
        try await reads.perform(file, for: .content) { _ in
            elapsed += .seconds(3600)
            try await Task.sleep(for: .milliseconds(400))
        }
    }

    func testExpiredRetryCannotOverlapAnOutstandingRead() async throws {
        try disk.put("a/plain.jpg")
        try disk.put("a/second.heic", "paired.heic")
        let lock = NSLock()
        var seconds = 0.0
        var elapsed = ContinuousClock.now
        var blocked: String?
        let gate = DispatchSemaphore(value: 0)
        let returned = expectation(description: "old physical read returned")
        defer { gate.signal() }
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } },
                                retryNow: { lock.withLock { elapsed } }, openImage: { file, _ in
            if lock.withLock({ blocked == nil }) {
                lock.withLock { blocked = file.name; seconds += 31 }
                if gate.wait(timeout: .now() + 5) == .timedOut { XCTFail("healthy sibling was blocked") }
                returned.fulfill()
            } else if file.name == lock.withLock({ blocked }) {
                XCTFail("a second physical read started for the stuck file")
            }
            return Resource(file.url)
        })
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        let first = await run()
        XCTAssertEqual(first.sources.first?.state, .finished)
        XCTAssertEqual(first.processed, 2)
        XCTAssertEqual(first.issues.map(\.stage), [.read])
        XCTAssertEqual(first.issues.first?.code, .fileTimeout)
        XCTAssertEqual(first.imported, 1)
        lock.withLock { elapsed += .seconds(3600) }
        let repeated = await run()
        XCTAssertEqual(repeated.issues.first?.code, .fileBusy)
        XCTAssertEqual(fake.physicalWrites, 1)
        gate.signal()
        await fulfillment(of: [returned], timeout: 2)
        try await restart()
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testProgressingImageCanOutlastDeadlineWithoutChangingTheSource() async throws {
        let url = try disk.put("a/progressive.jpg")
        let data = try Data(contentsOf: url) + Data(count: 4 << 20)
        try data.write(to: url)
        let lock = NSLock()
        var seconds = 0.0
        var temporary: URL?
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } }, openImage: { file, progress in
            let input = try SourceReads.copyImage(file) {
                lock.withLock { seconds += 12 }
                progress()
                Thread.sleep(forTimeInterval: 0.1)
            }
            temporary = input.url
            XCTAssertEqual(try Data(contentsOf: input.url), data)
            return input
        })
        let result = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        XCTAssertEqual(result.phase, .complete)
        XCTAssertGreaterThan(lock.withLock { seconds }, 30, "The slow transfer must actually outlast the deadline")
        XCTAssertEqual(fake.writes, [["progressive.jpg"]])
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary).path))
    }

    func testLargeDirectoryReportsWorkBeforeEveryImageIsRead() async throws {
        let count = 24
        for i in 0..<count { try disk.put("a/\(i).jpg") }
        let lock = NSLock()
        var opened = 0
        let reads = SourceReads(openImage: { file, _ in
            lock.withLock { opened += 1 }
            return Resource(file.url)
        })
        var partial = false
        let result = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
            .run(sources: [source]) { state in
                if state.processed > 0 && lock.withLock({ opened < count }) { partial = true }
            }
        XCTAssertTrue(partial)
        XCTAssertEqual(result.discovered, count)
        XCTAssertEqual(result.processed, count)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.skipped, count - 1)
    }

    func testUnavailableMemberCannotShrinkAKnownLivePhotoGroup() async throws {
        try disk.put("a/first.jpg", "paired.jpg")
        try disk.put("a/later.jpg", "paired.jpg")
        try disk.put("a/pair.mov", "paired.mov")
        let limited = await scan(budget: 1)
        XCTAssertTrue(limited.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
        try disk.put("a/healthy.mov", "above.mov")
        let lock = NSLock()
        var now = 0.0
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let reads = SourceReads(awakeNow: { lock.withLock { now } }, openImage: { file, _ in
            if file.name == "later.jpg" {
                lock.withLock { now += 31 }
                if gate.wait(timeout: .now() + 8) == .timedOut { XCTFail("stalled file blocked the scan") }
            }
            return Resource(file.url)
        })
        for _ in 0..<2 {
            let result = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
            XCTAssertEqual(fake.writes, [["healthy.mov"]])
            XCTAssertEqual(result.processed, result.discovered)
            XCTAssertEqual(result.issues.first?.stage, .read)
        }
    }

    func testHealthyRootsCanFinishWhileAnEarlierReadIsStillOutstanding() async throws {
        let lock = NSLock()
        var seconds: TimeInterval = 0
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = SourceReads(awakeNow: { lock.withLock { seconds } }, openImage: { file, _ in
            lock.withLock { seconds += 31 }
            if release.wait(timeout: .now() + 10) == .timedOut { XCTFail("Healthy roots stalled") }
            return Resource(file.url)
        })
        try disk.put("a/stuck.jpg")
        let first = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        XCTAssertEqual(first.issues.map(\.code), [.fileTimeout])
        XCTAssertTrue(fake.writes.isEmpty)

        let folders = try (0..<7).map { i -> SourceFolder in
            let file = try distinctMovie("folder-\(i)/clip-\(i).mov", marker: UInt8(i))
            return SourceFolder(file.deletingLastPathComponent())
        }
        let next = SyncRound(store: store, library: fake, encoder: encoder, reads: reads, listing: { folder, url in
            // Make the healthy directory reads overlap with the previous physical read.
            try await Task.sleep(for: .milliseconds(200))
            return try await folder.list(url)
        })
        let result = await next.run(sources: folders)
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.sources.map(\.state), folders.map { _ in .finished })
        XCTAssertEqual(Set(fake.writes.flatMap { $0 }), Set(folders.indices.map { "clip-\($0).mov" }))
        XCTAssertEqual(result.imported, folders.count)
    }

    func testUnsearchableDirectoryEntriesRecoverWithoutReimportingHealthyFiles() async throws {
        // Read permission allows enumeration. Without search permission, individual attributes fail.
        let parent = try disk.directory("a/restricted")
        _ = try distinctMovie("a/restricted/delayed.mov", marker: 1)
        try disk.put("a/healthy.mov", "above.mov")
        let fm = FileManager.default
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: parent.path)
        var now = ContinuousClock.now
        let reads = SourceReads(retryNow: { now })
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        let partial = await run()
        XCTAssertEqual(partial.phase, .partial)
        XCTAssertEqual(partial.sources.first?.state, .finished)
        XCTAssertEqual(fake.writes, [["healthy.mov"]])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        now += .seconds(60)
        let deferred = await run()
        XCTAssertEqual(deferred.issues.map(\.code), [.fileBackoff])
        XCTAssertEqual(deferred.imported, 0)
        now += .seconds(1740)
        let retried = await run()
        XCTAssertEqual(retried.phase, .complete)
        XCTAssertEqual(fake.writes, [["healthy.mov"], ["delayed.mov"]])
    }

    func testDisabledSourceCannotSubmitLateResults() async throws {
        let enabled = Switch()
        try disk.put("a/late.mov", "above.mov")
        let run = SyncRound(store: store, library: fake, encoder: encoder, allowed: enabled.on, listing: { folder, url in
            let page = try await folder.list(url)
            enabled.off()
            return page
        })
        let result = await run.run(sources: [source])
        XCTAssertEqual(result.phase, .paused)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRepeatedDuplicateSkipsSurviveDeletionWithoutBecomingReceipts() async throws {
        fake.add("plain.jpg", id: "external")
        try disk.put("a/first.jpg")
        try disk.put("a/second.jpg")
        let skipped = await scan()
        XCTAssertEqual(skipped.skipped, 2)
        fake.items.removeAll()
        let nowMissing = await scan()
        XCTAssertEqual(nowMissing.imported, 0)
        XCTAssertEqual(nowMissing.skipped, 2)
        fake.items.removeAll()
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.imported, 0)
        XCTAssertEqual(next.previous, 0)
        XCTAssertEqual(next.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testChangedImportedFileReportsSkipWithoutWaitingOrReimporting() async throws {
        let url = try disk.put("a/source.jpg")
        let first = await scan()
        XCTAssertEqual(first.imported, 1)
        try Data(contentsOf: Fixtures.original("paired.jpg")).write(to: url, options: .atomic)
        try await restart()
        let result = await scan()
        XCTAssertEqual(result.phase, .partial)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.sources.first?.previous, 1)
        XCTAssertEqual(result.retryCount, 0)
        XCTAssertEqual(result.issues.map(\.path), [source.root.appendingPathComponent("source.jpg").path])
        XCTAssertEqual(result.imported, 0)

        let missing = SourceFolder(disk.root.appendingPathComponent("offline"))
        let mixed = await scan([source, missing])
        XCTAssertEqual(mixed.phase, .partial)
        XCTAssertEqual(mixed.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testTemporaryResourcePressureRetriesWithoutChangingTheFileOrBudget() async throws {
        try disk.put("a/photo.jpg")
        try disk.put("a/clip.mov", "above.mov")
        var pressure: MediaError? = .memoryBusy
        let reads = SourceReads(openImage: { file, _ in
            if let pressure { throw pressure }
            return Resource(file.url)
        })
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        for error in [MediaError.memoryBusy, .spaceBusy] {
            pressure = error
            let busy = await run()
            XCTAssertEqual(busy.phase, .partial)
            XCTAssertEqual(busy.limited, 0)
            XCTAssertEqual(busy.sources.first?.state, .finished)
            XCTAssertEqual(fake.writes, [["clip.mov"]])
        }
        pressure = nil
        let result = await run()
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(fake.writes, [["clip.mov"], ["photo.jpg"]])
    }

    func testSourceBudgetCanBeRaisedWithoutResettingHistory() async throws {
        try disk.put("a/large.jpg")
        for _ in 0..<2 {
            let limited = await scan(budget: 1)
            XCTAssertEqual(limited.phase, .partial)
            XCTAssertEqual(limited.limited, 1)
            XCTAssertEqual(limited.retryCount, 0)
            XCTAssertTrue(fake.writes.isEmpty)
        }
        let ready = await scan()
        XCTAssertEqual(ready.imported, 1)
        let repeated = await scan()
        XCTAssertEqual(repeated.sources.first?.previous, 1)
        XCTAssertEqual(repeated.imported, 0)
    }

    func testModelFailureStillAllowsVideoAndNativePair() async throws {
        try disk.put("a/new.jpg")
        try disk.put("a/x.heic", "paired.heic")
        try disk.put("a/x.mov", "paired.mov")
        try disk.put("b/normal.mov", "above.mov")
        let unavailable = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let result = await SyncRound(store: store, library: fake, encoder: unavailable).run(sources: [source, other])
        XCTAssertEqual(result.phase, .action)
        XCTAssertEqual(Set(fake.writes), [["x.heic", "x.mov"], ["normal.mov"]])
    }

    func testUnreadableSwitchedOrRevokedLibraryCannotAuthorizeWrites() async throws {
        for n in 0..<4 { fake.add("above.mov", id: "anchor-\(n)") }
        _ = await scan()
        try disk.put("a/new.mov", "above.mov")
        fake.catalogFailure = SyncProblem("no permission")
        let unavailable = await scan()
        XCTAssertEqual(unavailable.phase, .action)
        fake.catalogFailure = nil
        fake.add("paired.jpg", id: "other")
        fake.readFailure = LibraryUnavailable(errorDescription: "revoked")
        let revoked = await scan()
        XCTAssertEqual(revoked.phase, .action)
        fake.readFailure = nil
        fake.items.removeAll()
        fake.add("above.mov", id: "unrelated")
        let switched = await scan()
        XCTAssertEqual(switched.phase, .action)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSourceAndPhotosVideoNamesAreBothRecognizedAcrossScans() async throws {
        // Either name may be encountered first. Photos reports the other.
        fake.reportedName = { $0 == "source.mov" ? "clock.mov" : "source.mov" }
        try disk.put("a/source.mov", "above.mov")
        try disk.put("a/nested/source.mov", "above.mov")
        try disk.put("a/clock.mov", "above.mov")
        let first = await scan()
        XCTAssertEqual(first.imported, 1)
        XCTAssertEqual(first.skipped, 2)
        try await restart()
        fake.reportedName = { $0 }
        for (i, name) in ["source.mov", "clock.mov", "CLOCK.mov"].enumerated() {
            _ = try distinctMovie("b/\(i)/\(name)", marker: UInt8(i))
        }
        let next = await scan([other])
        XCTAssertEqual(next.imported, 1)
        XCTAssertEqual(next.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 2)
        XCTAssertEqual(fake.writes.last, ["CLOCK.mov"])
    }

    func testLongVideosAreFetchedOnlyForNameCollisions() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 10.001
        fake.add("equal.mov", id: "boundary")
        fake.items["boundary"]?.asset.duration = 10
        fake.add("below.mov", id: "unknown")
        fake.items["unknown"]?.asset.duration = 0
        _ = await scan()
        XCTAssertEqual(Set(fake.reads.map(\.id)), ["boundary", "unknown"])
        fake.reads.removeAll()
        try disk.put("a/above.mov", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
        let fetched = fake.reads.count
        _ = await scan()
        XCTAssertGreaterThan(fetched, 0)
        XCTAssertEqual(fake.reads.count, fetched)
    }
}

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func on() -> Bool { lock.withLock { active } }
    func off() { lock.withLock { active = false } }
}
