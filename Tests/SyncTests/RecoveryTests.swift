import XCTest
import SQLite3
import AppKit
import Photos

final class RecoveryTests: SyncTestCase {
    func testMissingEditedPairStaysLinkedWhileRevertedVideoIsRechecked() async throws {
        let child = SourceFolder(try disk.directory("a/backup"))
        try store.setSources([child])
        let edit = try disk.secondPair(in: "render")
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        fake.items["keeper"]?.asset.edited = true
        fake.items["keeper"]?.files[.edit] = edit.photo
        fake.items["keeper"]?.files[.editMotion] = edit.movie
        fake.add("above.mov", id: "video")
        fake.items["video"]?.asset.edited = true
        fake.items["video"]?.files[.edit] = Fixtures.original("below.mov")
        fake.add("plain.jpg", id: "anchor")
        _ = try disk.secondPair(in: "a/backup")
        try disk.put("a/backup/renamed.mov", "below.mov")
        try disk.put("a/backup/independent.mov", "equal.mov")
        let first = await scan([child])
        XCTAssertEqual(first.decisions["与图库编辑版内容相同"], 3)
        XCTAssertEqual(fake.writes, [["independent.mov"]])
        fake.items["created-0"] = nil
        try store.setSources([source])
        try await restart()
        let parent = await scan()
        XCTAssertEqual(parent.previous, 1)
        XCTAssertEqual(parent.targets, 0)
        XCTAssertEqual(parent.decisions["与图库编辑版内容相同"], 3)
        fake.items["keeper"] = nil
        fake.items["video"]?.asset.edited = false
        fake.items["video"]?.asset.revision = "2"
        fake.items["video"]?.files[.edit] = nil
        try await restart()
        let unmapped = await scan()
        XCTAssertEqual(unmapped.targets, 1)
        XCTAssertEqual(unmapped.imported, 1)
        XCTAssertEqual(fake.writes.last, ["renamed.mov"])
        XCTAssertEqual(fake.writes.filter { $0 == ["independent.mov"] }.count, 1)
    }

    func testRejectedVideoSurvivesRestartAndOnlyBlocksThatFileVersion() async throws {
        let movie = try disk.put("a/private-clip.mov", "above.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        let rejected = await scan()
        XCTAssertEqual(rejected.issues.map(\.diagnosticKey), ["videoRejected/3302"])
        XCTAssertEqual(rejected.phase, .partial)
        XCTAssertNil(rejected.pending)
        XCTAssertTrue(try store.links().isEmpty)
        try await restart()

        fake.result = nil
        try disk.put("a/healthy.jpg")
        let automatic = await scan()
        XCTAssertEqual(fake.writes, [["private-clip.mov"], ["healthy.jpg"]])
        XCTAssertEqual(automatic.issues.map(\.diagnosticKey), ["videoPreviouslyRejected/3302"])
        XCTAssertTrue(automatic.issues.first?.reason.contains("立即扫描") == true)
        XCTAssertEqual(automatic.processed, 2)
        XCTAssertEqual(automatic.imported, 1)
        XCTAssertEqual(automatic.targets, 1)
        XCTAssertEqual(automatic.skipped, 0)
        XCTAssertEqual(automatic.previous, 0)
        XCTAssertNil(automatic.pending)

        let log = SyncLog(folder: disk.root)
        try log.append(rejected, round: "first", elapsed: 1, trigger: .start)
        try log.append(automatic, round: "second", elapsed: 1, trigger: .timer)
        let text = try String(contentsOf: disk.root.appendingPathComponent("sync.jsonl"), encoding: .utf8)
        XCTAssertFalse(text.contains("private-clip"))
        XCTAssertFalse(text.contains(disk.root.path))
        XCTAssertFalse(text.contains("立即扫描"))
        let events = try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(events.count, 2)
        for (event, code) in zip(events, ["videoRejected/3302", "videoPreviouslyRejected/3302"]) {
            XCTAssertEqual(event["reasons"] as? [String: Int], [code: 1])
            let sources = try XCTUnwrap(event["sources"] as? [[String: Any]])
            XCTAssertEqual(sources.first?["reasons"] as? [String: Int], [code: 1])
        }

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: movie.path)
        let changed = await scan()
        XCTAssertEqual(changed.targets, 1)
        XCTAssertEqual(changed.phase, .complete)
        XCTAssertEqual(fake.writes.last, ["private-clip.mov"])
        XCTAssertEqual(fake.physicalWrites, 3)
    }

    func testOtherRejectionsAndPhotoFailuresRemainRetryable() async throws {
        try disk.put("a/photo.jpg")
        try disk.put("b/movie.mov", "above.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        let photo = await scan()
        XCTAssertEqual(photo.issues.map(\.stage), [.write])
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.notEnoughSpace))
        let movie = await scan([other])
        XCTAssertEqual(movie.issues.map(\.stage), [.write])
        fake.result = nil
        let recovered = await scan([source, other])
        XCTAssertEqual(recovered.targets, 2)
        XCTAssertEqual(recovered.phase, .complete)
    }

    func testRecoveringAnEarlierSaveDoesNotAddItemsToAnEmptySource() async throws {
        try disk.put("a/video.mov", "above.mov")
        fake.result = .unknown
        let interrupted = await scan()
        XCTAssertEqual(interrupted.pending, .create)
        fake.add("above.mov", id: try XCTUnwrap(fake.lastPlaceholder))
        fake.result = nil
        let result = await scan([other])
        XCTAssertEqual(result.recovered, 1)
        XCTAssertEqual(result.processed, 0)
        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.targets, 0)
        XCTAssertEqual(result.sources.first?.imported, 0)
        XCTAssertTrue(result.headline.contains("无新增"))
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testRecoveryAndNewSaveAreCountedSeparately() async throws {
        try disk.put("a/first.mov", "above.mov")
        fake.result = .unknown
        _ = await scan()
        fake.add("above.mov", id: try XCTUnwrap(fake.lastPlaceholder))
        fake.result = nil
        try disk.put("b/new.jpg")
        let result = await scan([other])
        XCTAssertEqual(result.recovered, 1)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.sources.first?.imported, 1)
        XCTAssertTrue(result.headline.contains("新增 1 项"))
    }

    func testSharedAlbumSampleCanConfirmTheLibraryWithoutBlockingAnImport() async throws {
        fake.add("plain.jpg", id: "sharedA")
        fake.add("plain.jpg", id: "sharedB")
        _ = await scan()
        try await restart()
        fake.items.removeAll()
        fake.sharedAlbumCopies = ["sharedA", "sharedB"]
        try disk.put("a/new.jpg")
        let result = await scan()
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(fake.writes, [["new.jpg"]])
        XCTAssertTrue(result.cleanup.isEmpty)
    }

    func testSharedCopyCannotExplainTheLossOfAPersonalLibrarySample() async throws {
        fake.add("plain.jpg", id: "personal")
        fake.add("plain.jpg", id: "shared")
        _ = await scan()
        fake.items.removeAll()
        fake.sharedAlbumCopies = ["shared"]
        try disk.put("a/new.jpg")
        let result = await scan()
        XCTAssertEqual(result.phase, .action)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLostReceiptRequiresMatchingPlaceholderKindAndLiveStatus() async throws {
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        fake.result = .unknown
        let lost = await scan()
        XCTAssertEqual(lost.pending, .create)
        XCTAssertEqual(lost.imported, 0)
        XCTAssertTrue(try store.links().isEmpty)
        let id = try XCTUnwrap(fake.lastPlaceholder)
        try await restart()
        fake.result = nil
        for item in [nil, "above.mov", "paired.jpg"] {
            if let item { fake.add(item, id: id) }
            let unresolved = await scan()
            XCTAssertEqual(unresolved.headline, "等待 Photos 确认")
            XCTAssertEqual(unresolved.pending, .create)
        }
        fake.add("paired.jpg", id: id, paired: "paired.mov")
        let found = await scan()
        XCTAssertEqual(found.recovered, 2)
        let links = try store.links()
        XCTAssertEqual(Set(links.map(\.role)), [.still, .motion])
        XCTAssertTrue(links.allSatisfy { $0.target == id && $0.basis == .imported })
        XCTAssertEqual(found.imported, 0)
        XCTAssertEqual(found.targets, 0)
        let next = await scan()
        XCTAssertEqual(next.recovered, 0)
        XCTAssertEqual(next.sources.first?.previous, 2)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testInterruptedBatchCountsOnlySubmittedInputs() async throws {
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        try disk.put("a/other.mov", "above.mov")
        fake.result = .unknown
        let report = await scan()
        XCTAssertEqual(report.pending, .create)
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertEqual(report.imported, 0)
        XCTAssertEqual(report.sources.first?.processed, report.processed)
        XCTAssertLessThanOrEqual(report.processed, report.discovered)
    }

    func testConfirmedWriteWithDelayedLookupKeepsReceiptWithoutWaitingForConfirmation() async throws {
        try disk.put("a/video.mov", "above.mov")
        fake.result = .saved("not-visible-yet")
        let saved = await scan()
        XCTAssertEqual(saved.headline, "本轮已结束 · 新增 1 项")
        XCTAssertEqual(saved.activity, "已保存，待下次核对图库")
        XCTAssertNil(saved.pending)
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.previous, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testDisconnectAtFinalSourceCheckDoesNotCommit() async throws {
        try disk.put("a/still.jpg", "paired.jpg")
        try disk.put("a/motion.mov", "paired.mov")
        let root = try XCTUnwrap(source).root
        let offline = disk.root.appendingPathComponent("gone")
        fake.beforeWrite = { moveSource(root, to: offline) }
        let interrupted = await scan()
        XCTAssertEqual(interrupted.phase, .offline)
        XCTAssertTrue(interrupted.issues.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertNil(try store.pending())

        fake.beforeWrite = nil
        try FileManager.default.moveItem(at: offline, to: root)
        let next = await scan()
        XCTAssertEqual(next.targets, 1)
        XCTAssertEqual(fake.writes, [["still.jpg", "motion.mov"]])
    }

    func testMissingFileAtFinalCheckBelongsToItsSource() async throws {
        try disk.put("a/still.jpg", "paired.jpg")
        let motion = try disk.put("a/motion.mov", "paired.mov")
        let moved = disk.root.appendingPathComponent("gone.mov")
        fake.beforeWrite = { moveSource(motion, to: moved) }
        let result = await scan()
        XCTAssertEqual(result.sources.first?.state, .finished)
        XCTAssertEqual(result.issues.map(\.stage), [.read])
        XCTAssertEqual(result.issues.first?.sourceID, source.id)
        XCTAssertEqual(result.issues.first?.path, source.root.appendingPathComponent(motion.lastPathComponent).path)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertNil(try store.pending())
    }

    func testDisconnectAfterSaveStopsBeforeDuplicateWrite() async throws {
        try disk.put("a/original.jpg")
        try disk.put("a/subfolder/copy.jpg")
        try disk.put("b/also.jpg")
        let root = try XCTUnwrap(source).root
        let offline = disk.root.appendingPathComponent("gone")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.beforeCallback = { [weak fake] in
            guard let id = fake?.lastPlaceholder else { return }
            fake?.items[id]?.files[.original] = Fixtures.original("plain.jpg")
            moveSource(root, to: offline)
            gate.continuation.finish()
        }
        let duplicateSource = other.id
        let first = await SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            if folder.id == duplicateSource { for await _ in gate.stream {} }
            return try await folder.list(url)
        }).run(sources: [source, other])
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertEqual(first.phase, .partial)
        XCTAssertEqual(first.targets, 1)
        XCTAssertEqual(first.message, "已保存，待下次核对图库")
        XCTAssertEqual(ProgressSnapshot(first).recoveryRoots, [source.id])
        XCTAssertNil(try store.pending())
        fake.beforeCallback = nil
        let second = await scan([source, other])
        XCTAssertEqual(second.skipped, 1)
        XCTAssertEqual(second.targets, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testVerificationFailureKeepsSavedCounts() async throws {
        fake.add("paired.mov", id: "old")
        try disk.put("a/part.jpg", "paired.jpg")
        fake.beforeCallback = { [weak fake] in fake?.readFailure = LibraryUnavailable(errorDescription: "offline") }
        let result = await scan()
        XCTAssertEqual(result.phase, .action)
        XCTAssertNil(result.pending)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.targets, 1)
        fake.readFailure = nil
        let resumed = await scan()
        XCTAssertEqual(resumed.cleanupCount, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testTimeoutBlocksNewWritersUntilLateSaveSettles() async throws {
        try disk.put("a/new.mov", "above.mov")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.didStart = { for await _ in gate.stream {} }
        let timeout = await scan(timeout: .milliseconds(100))
        XCTAssertEqual(timeout.pending, .create)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertEqual(timeout.headline, "等待 Photos 确认")
        let blocked = await scan()
        XCTAssertEqual(blocked.pending, .create)
        XCTAssertEqual(fake.physicalWrites, 1)
        gate.continuation.finish()
        try await restart()
        let receipt = try XCTUnwrap(store.links().first)
        XCTAssertEqual(receipt.target, fake.lastPlaceholder)
        XCTAssertNil(receipt.content)
        let settled = await scan()
        XCTAssertEqual(settled.phase, .complete)
        XCTAssertEqual(settled.sources.first?.previous, 1)
        XCTAssertEqual(fake.maximumConcurrentWrites, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testLockedDatabaseAfterSaveRecoversExactlyOnce() async throws {
        try disk.put("a/receipt.jpg")
        let lock = try SQLiteFixture(disk.database)
        fake.beforeCallback = { lock.execute("BEGIN IMMEDIATE") }
        let interrupted = await scan()
        XCTAssertEqual(interrupted.pending, .create)
        lock.execute("ROLLBACK")
        fake.beforeCallback = nil
        try await restart()
        let recovered = await scan()
        XCTAssertEqual(recovered.recovered, 1)
        XCTAssertEqual(recovered.targets, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    private func pendingRemoval(mixed: Bool = false) async throws {
        let keeper = Asset(id: "kept", name: "paired.jpg", kind: .photo, revision: "1", live: true)
        let old = Asset(id: "old", name: "paired.mov", kind: .video, revision: "1")
        let pair = PairRecord(identity: "pair", target: keeper.id, members: [old.id], audio: true, status: .verify,
                              candidateIDs: [old.id])
        var groups = [CleanupGroup(target: keeper, old: [old], evidence: .live(pair, natives: [keeper]))]
        if mixed {
            let winner = Asset(id: "winner", name: "new.jpg", kind: .photo, revision: "1")
            let victim = Asset(id: "victim", name: "old.jpg", kind: .photo, revision: "1")
            let content = try Resource(Fixtures.original("plain.jpg")).contentID()
            let upgrade = PhotoUpgrade(winner: content, old: [victim.id: content])
            groups.append(CleanupGroup(target: winner, old: [victim], evidence: .photo(upgrade, details: [:])))
        }
        try store.begin(.removals(groups.map(Intent.Removal.init)))
        try await restart()
    }

    func testPendingRemovalRequiresReviewEvenWhenSourceAvailabilityChanges() async throws {
        try await pendingRemoval()
        fake.add("paired.jpg", id: "kept", paired: "paired.mov")
        let folder = SourceFolder(disk.root.appendingPathComponent("offline"))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.id) }
        for pass in 0...2 {
            if pass == 1 { try disk.put("offline/new.jpg") }
            if pass == 2 { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.id) }
            let result = await SyncRound(store: store, library: fake, encoder: encoder).run(sources: [folder])
            let snapshot = ProgressSnapshot(result)
            XCTAssertEqual(snapshot.sourceStatus(folder.id) != nil, pass != 1)
            XCTAssertEqual(result.issues.isEmpty, pass != 2)
            XCTAssertTrue(snapshot.recoveryRoots.isEmpty)
            XCTAssertEqual(result.headline, "等待 Photos 确认")
            XCTAssertEqual(result.pending, .removal)
            XCTAssertTrue(result.activity.contains("人工核实"))
        }
        XCTAssertEqual(fake.catalogs, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testPendingRemovalReportsEachRecoveredSourceBeforeTheNextProbeFinishes() async throws {
        try await pendingRemoval()
        let previous = Set([source.id, other.id])
        var sawPartialRecovery = false
        let result = await SyncRound(store: store, library: fake, encoder: encoder).run(sources: [source, other]) {
            guard $0.pending == .removal else { return }
            let snapshot = ProgressSnapshot($0, offline: previous)
            if snapshot.offlineRoots.count == 1 { sawPartialRecovery = true }
            XCTAssertTrue(snapshot.recoveryRoots.isEmpty)
            XCTAssertEqual(snapshot.round.phase, .awaitingPhotos)
        }
        XCTAssertTrue(sawPartialRecovery)
        XCTAssertTrue(ProgressSnapshot(result, offline: previous).offlineRoots.isEmpty)
        XCTAssertEqual(result.pending, .removal)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUnconfirmedMixedRemovalStopsAllWritesAfterRestart() async throws {
        try await pendingRemoval(mixed: true)
        try disk.put("a/new.jpg")
        let state = await SyncRound(store: store, library: fake, encoder: encoder).run(sources: [source])
        XCTAssertEqual(state.pending, .removal)
        XCTAssertEqual(state.headline, "等待 Photos 确认")
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUpgradeRechecksUnclassifiedTIFFAndUnversionedMotion() async throws {
        let photo = source.root.appendingPathComponent("renamed.jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: Fixtures.original("plain.jpg"))))
        try XCTUnwrap(bitmap.tiffRepresentation).write(to: photo)
        let movie = try disk.put("a/old.mov", "paired.mov")
        let image = try SourceFile(folder: source, url: photo, kind: .photo)
        let motion = try SourceFile(folder: source, url: movie, kind: .video)
        try store.saveInfo(MediaInfo(kind: .photo), key: image.fileKey, part: .original, version: image.stamp)
        try store.savePrint(nil, key: image.fileKey, part: .original, version: image.stamp)
        try store.save(PairRecord(identity: "11111111-2222-3333-4444-555555555555", target: "native",
                                  members: [], audio: true, status: .verify, covered: [motion.fileKey: motion.stamp]))
        try await restart()
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        let changed = try disk.put("library/new.mov", "paired.mov")
        try (Data(contentsOf: changed) + Data([0])).write(to: changed)
        fake.items["native"]?.files[.motion] = changed
        fake.items["native"]?.asset.revision = "new"
        // The new target is seen before the source becomes available.
        _ = await SyncRound(store: store, library: fake, encoder: encoder).run(sources: [])
        let result = await SyncRound(store: store, library: fake, encoder: encoder).run(sources: [source])
        XCTAssertEqual(result.discovered, 1)
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testFailedTransactionDoesNotExposePartialResultsAfterRestart() async throws {
        try store.set("first", "previous")
        XCTAssertThrowsError(try store.transaction {
            try store.set("first", "updated")
            try store.set("second", "added")
            throw SyncProblem("interrupted")
        })
        try await restart()
        XCTAssertEqual(try store.setting("first"), "previous")
        XCTAssertNil(try store.setting("second"))
    }

    func testExclusiveStoreAndFutureVersionRefusal() throws {
        XCTAssertThrowsError(try Store(at: disk.database))
        XCTAssertThrowsError(try store.setSources([source, source]))
        let future = disk.root.appendingPathComponent("future.sqlite")
        try SQLiteFixture(future).execute("PRAGMA user_version = 999")
        let before = try Data(contentsOf: future)
        XCTAssertThrowsError(try Store(at: future))
        XCTAssertEqual(try Data(contentsOf: future), before)
    }
}

final class CrashRecoveryTests: XCTestCase {
    func testProcessInterruption() async throws {
        let key = "PHOTOSYNC_TEST_CRASH_DB"
        let fake = FakeLibrary()
        let encoder = Fixtures.encoder
        if let path = ProcessInfo.processInfo.environment[key] {
            let db = URL(fileURLWithPath: path)
            let folder = SourceFolder(db.deletingLastPathComponent().appendingPathComponent("crash"))
            let records = try Store(at: db)
            try records.setSources([folder])
            fake.didStart = { Darwin._exit(42) }
            _ = await SyncRound(store: records, library: fake, encoder: encoder).run(sources: [folder])
            return XCTFail("Expected a write to start")
        }
        let disk = try FixtureDirectory()
        let db = disk.database
        let folder = SourceFolder(try disk.directory("crash"))
        try disk.put("crash/file.mov", "above.mov")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "PhotoSyncTests.CrashRecoveryTests/testProcessInterruption", Bundle(for: Self.self).bundlePath]
        child.environment = [key: db.path, "PATH": "/usr/bin:/bin", "HOME": disk.root.path]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 42)
        let result = await SyncRound(store: try Store(at: db), library: fake, encoder: encoder).run(sources: [folder])
        XCTAssertEqual(result.pending, .create)
        XCTAssertTrue(fake.writes.isEmpty)
    }
}

// A second SQLite client can supply a legacy file or simulate a competing writer.
final class SQLiteFixture {
    private let db: OpaquePointer
    init(_ file: URL) throws {
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &connection), SQLITE_OK)
        db = try XCTUnwrap(connection)
    }
    deinit { sqlite3_close(db) }

    func loadV1(_ scenario: String, files: [String: SourceFile] = [:]) throws {
        for name in ["Sync", scenario] {
            let url = Fixtures.repo.appendingPathComponent("Tests/Fixtures/Legacy\(name)-v1.sql")
            var script = try String(contentsOf: url, encoding: .utf8)
            for (key, file) in files {
                script = script.replacingOccurrences(of: "@\(key).path", with: file.url.path.replacingOccurrences(of: "'", with: "''"))
                    .replacingOccurrences(of: "@\(key).stamp", with: file.stamp)
            }
            execute(script)
        }
    }

    func execute(_ sql: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, file: file, line: line)
    }
}
