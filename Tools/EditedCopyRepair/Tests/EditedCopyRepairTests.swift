import XCTest

// No entry point, Photos adapter, production manifest or source mount is used here.
final class EditedCopyRepairTests: SyncTestCase {
    private func fixture() async throws -> RepairBatch {
        let pair = try disk.secondPair(in: "a")
        let clip = try disk.put("a/export.mov", "below.mov")
        try disk.put("a/control.mov", "equal.mov")
        fake.add("plain.jpg", id: "anchor")
        fake.add("paired.jpg", id: "old-live", paired: "paired.mov")
        let render = try disk.secondPair(in: "renders")
        fake.items["old-live"]?.asset.edited = true
        fake.items["old-live"]?.files[.edit] = render.photo
        fake.items["old-live"]?.files[.editMotion] = render.movie
        fake.add("above.mov", id: "old-video")
        fake.items["old-video"]?.asset.edited = true
        fake.items["old-video"]?.files[.edit] = Fixtures.original("below.mov")
        let normal = await scan()
        XCTAssertEqual(normal.decisions[EditedInput.skipReason], 3)
        XCTAssertEqual(normal.targets, 1)
        let keep = fake.items
        // Recreate the old bug through actual import receipts, with the two
        // edited targets temporarily absent from the simulated catalog.
        fake.items["old-live"] = nil
        fake.items["old-video"] = nil
        let legacy = await scan()
        XCTAssertEqual(legacy.imported, 3)
        XCTAssertEqual(legacy.targets, 2)
        fake.items.merge(keep) { present, _ in present }
        func input(_ url: URL, _ kind: MediaKind) throws -> RepairSource {
            let file = try SourceFile(folder: source, url: url, kind: kind)
            let target = try XCTUnwrap(store.success(file))
            return RepairSource(source: file.sourceID, relative: file.relativePath, stamp: file.stamp,
                                target: target, content: try Resource(url).contentID())
        }
        let still = try input(pair.photo, .photo)
        let motion = try input(pair.movie, .video)
        let video = try input(clip, .video)
        let info = try await Media.inspect(pair.photo, kind: .photo)
        let live = RepairEntry(keep: "old-live", keepVersion: "1", copyVersion: "1", original: still,
                               motion: motion, identity: try XCTUnwrap(info.liveID))
        let movie = RepairEntry(keep: "old-video", keepVersion: "1", copyVersion: "1", original: video,
                                motion: nil, identity: nil)
        return try RepairBatch(entries: [live, movie], digest: "fixture")
    }

    private func assertNoClaim(_ batch: RepairBatch) throws {
        var targets = [String]()
        try store.forEachImport { _, _, id in targets.append(id) }
        XCTAssertEqual(targets, ["created-0"])
        for item in batch.entries {
            if let identity = item.identity { XCTAssertNil(try store.pair(identity)) }
            for file in item.files {
                let cached = try store.cached(file.path, part: .original, version: file.stamp)
                XCTAssertFalse(cached.confirmed)
                XCTAssertEqual(cached.content, file.content)
            }
        }
        XCTAssertNil(try store.pending())
    }

    func testRepairedStateMatchesCleanScan() async throws {
        let batch = try await fixture()
        let writes = fake.physicalWrites
        try await batch.verify(in: fake, removed: false)
        XCTAssertEqual(try batch.state(in: store), .ready)
        try batch.begin(in: store)
        for item in batch.entries { fake.items[item.copy] = nil }
        try batch.acknowledge(in: store)
        try await batch.finish(in: store, library: fake)
        XCTAssertEqual(try batch.state(in: store), .completed)
        try assertNoClaim(batch)
        try await restart()
        let result = await scan()
        XCTAssertEqual(result.decisions[EditedInput.skipReason], 3)
        XCTAssertEqual(result.previous, 1)
        XCTAssertEqual(fake.physicalWrites, writes)
        for item in batch.entries { fake.items[item.keep] = nil }
        try assertNoClaim(batch)
        let next = await scan()
        XCTAssertEqual(next.imported, 3)
    }

    func testCompletedRepairSurvivesParentRescan() async throws {
        let batch = try await fixture()
        try batch.begin(in: store)
        for item in batch.entries { fake.items[item.copy] = nil }
        try batch.acknowledge(in: store)
        try await batch.finish(in: store, library: fake)
        let file = batch.entries[0].original
        try store.execute("INSERT INTO files VALUES(?,?,?,?,NULL,NULL)", [
            .text((file.source as NSString).deletingLastPathComponent), .text("a/" + file.relative), .text(file.stamp), .text(EditedInput.skipReason)
        ])
        XCTAssertEqual(try batch.state(in: store), .completed)
        try assertNoClaim(batch)
    }

    func testRepairRecoveryDoesNotResubmit() async throws {
        let batch = try await fixture()
        let writes = fake.physicalWrites
        try batch.begin(in: store)
        try await restart()
        XCTAssertEqual(try batch.state(in: store), .uncertain)
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertThrowsError(try store.reject(video: nil))
        let blocked = await scan()
        XCTAssertEqual(blocked.pending, .removal)
        for item in batch.entries { fake.items[item.copy] = nil }
        do { try await batch.finish(in: store, library: fake); XCTFail("absence is not success") } catch {}
        try batch.acknowledge(in: store)
        try await restart()
        XCTAssertEqual(try batch.state(in: store), .acknowledged)
        try store.execute("CREATE TEMP TRIGGER stop_repair BEFORE DELETE ON pairs BEGIN SELECT RAISE(ABORT,'fault'); END")
        do { try await batch.finish(in: store, library: fake); XCTFail("expected rollback") } catch {}
        XCTAssertEqual(try batch.state(in: store), .acknowledged)
        try await restart()
        try await batch.finish(in: store, library: fake)
        try assertNoClaim(batch)
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertEqual(fake.physicalWrites, writes)
    }

    func testLocalSafetyChecksRequireCorrectLibraryPausedSyncAndNoUserMetadata() throws {
        let expected = disk.root.appendingPathComponent("Main.photoslibrary", isDirectory: true)
        let original = expected.appendingPathComponent("originals/1/sample.heic")
        let clone = disk.root.appendingPathComponent("Main.photoslibrary-copy/originals/1/sample.heic")
        XCTAssertNoThrow(try RepairChecks.library(expected, contains: original))
        XCTAssertThrowsError(try RepairChecks.library(expected, contains: clone))
        XCTAssertThrowsError(try RepairChecks.library(expected, contains: nil))
        XCTAssertThrowsError(try RepairChecks.paused(store))
        try store.set("paused", "0")
        XCTAssertThrowsError(try RepairChecks.paused(store))
        try store.set("paused", "1")
        XCTAssertNoThrow(try RepairChecks.paused(store))
        XCTAssertNoThrow(try RepairChecks.copy(favorite: false, albums: 0, caption: nil, keywords: []))
        XCTAssertThrowsError(try RepairChecks.copy(favorite: true, albums: 0, caption: nil, keywords: []))
        XCTAssertThrowsError(try RepairChecks.copy(favorite: false, albums: 1, caption: nil, keywords: []))
        XCTAssertThrowsError(try RepairChecks.copy(favorite: false, albums: 0, caption: "description", keywords: []))
        XCTAssertThrowsError(try RepairChecks.copy(favorite: false, albums: 0, caption: nil, keywords: ["tag"]))
    }

    func testReadOnlyPreviewCannotWriteOrAcquireTheAppLock() async throws {
        let batch = try await fixture()
        let preview = try Store(at: disk.database, access: .readOnly)
        XCTAssertEqual(try batch.state(in: preview), .ready)
        XCTAssertThrowsError(try batch.begin(in: preview))
        XCTAssertThrowsError(try Store(at: disk.database, access: .maintenance))
        XCTAssertNil(try store.pending())
        let missing = disk.root.appendingPathComponent("does-not-exist.sqlite")
        XCTAssertThrowsError(try Store(at: missing, access: .readOnly))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testReceiptAliasOrInterruptedReadCannotRevokeOtherHistory() async throws {
        let batch = try await fixture()
        let original = batch.entries[0].original
        let path = URL(fileURLWithPath: original.path)
        let parent = path.deletingLastPathComponent().deletingLastPathComponent()
        let nested = path.deletingLastPathComponent().lastPathComponent + "/" + path.lastPathComponent
        try store.execute("INSERT INTO files VALUES(?,?,?,NULL,?,?)",
                          [.text(parent.path), .text(nested), .text(original.stamp), .text("another"), .text(original.stamp)])
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertNil(try store.pending())
        fake.denied[batch.entries[0].keep] = [.editMotion]
        do { try await batch.verify(in: fake, removed: false); XCTFail("incomplete") } catch {}
        XCTAssertNil(try store.pending())
    }

    func testOlderMotionCacheRequiresExactPriorVersionAndCurrentPhotosProof() async throws {
        let original = try await fixture()
        let live = original.entries[0]
        let key = Store.Value.text("asset:" + live.copy)
        try store.execute("UPDATE analysis SET revision='2' WHERE key=? AND representation='original'", [key])
        let reviewed = RepairEntry(keep: live.keep, keepVersion: live.keepVersion, copyVersion: "2",
                                   original: live.original, motion: live.motion, identity: live.identity,
                                   historicalCache: .init(original: "2", motion: "1"))
        let batch = try RepairBatch(entries: [reviewed, original.entries[1]], digest: "cache-snapshot")
        do { try await batch.verify(in: fake, removed: false); XCTFail("old cache cannot prove current asset") } catch {}
        fake.items[live.copy]?.asset.revision = "2"
        try await batch.verify(in: fake, removed: false)
        XCTAssertEqual(try batch.state(in: store), .ready)
        try store.execute("UPDATE analysis SET revision='3' WHERE key=? AND representation='motion'", [key])
        XCTAssertThrowsError(try batch.begin(in: store))
        try store.execute("UPDATE analysis SET revision='1' WHERE key=? AND representation='motion'", [key])
        try batch.begin(in: store)
        for item in batch.entries { fake.items[item.copy] = nil }
        try batch.acknowledge(in: store)
        try await restart()
        try await batch.finish(in: store, library: fake)
        XCTAssertEqual(try batch.state(in: store), .completed)
        try assertNoClaim(batch)
    }

    func testTwoOldResourcesDoNotProveCurrentMotionOrPermitChangedPairHistory() async throws {
        let original = try await fixture()
        let live = original.entries[0]
        let reviewed = RepairEntry(keep: live.keep, keepVersion: live.keepVersion, copyVersion: "2",
                                   original: live.original, motion: live.motion, identity: live.identity,
                                   historicalCache: .init(original: "1", motion: "1"))
        let batch = try RepairBatch(entries: [reviewed, original.entries[1]], digest: "both-old")
        fake.items[live.copy]?.asset.revision = "2"
        XCTAssertEqual(try batch.state(in: store), .ready)
        try await batch.verify(in: fake, removed: false)
        fake.items[live.copy]?.files[.motion] = Fixtures.original("paired.mov")
        do { try await batch.verify(in: fake, removed: false); XCTFail("new motion must be hashed") } catch {}
        let identity = try XCTUnwrap(live.identity)
        var record = try XCTUnwrap(store.pair(identity))
        record.revisions[live.copy] = "3"
        try store.save(record)
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertNil(try store.pending())
    }

    func testStaleNonContentRecordPreventsEvenBeginningRepair() async throws {
        let batch = try await fixture()
        let key = "asset:" + batch.entries[0].copy
        try store.execute("UPDATE analysis SET revision='old' WHERE key=? AND kind='info'", [.text(key)])
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertNil(try store.pending())
    }

    func testRepairCannotSettleDifferentBatchOrPartialDeletion() async throws {
        let batch = try await fixture()
        let different = try RepairBatch(entries: batch.entries, digest: "not the confirmed batch")
        try batch.begin(in: store)
        XCTAssertThrowsError(try different.acknowledge(in: store))
        try batch.acknowledge(in: store)
        XCTAssertThrowsError(try batch.reject(in: store))
        fake.items[batch.entries[0].copy] = nil
        do { try await batch.finish(in: store, library: fake); XCTFail("one copy remains") } catch {}
        XCTAssertEqual(try batch.state(in: store), .acknowledged)
        XCTAssertNotNil(try store.pair(try XCTUnwrap(batch.entries[0].identity)))
    }

    func testRepairBackupIncludesWALAndRefusesToOverwrite() async throws {
        let batch = try await fixture()
        let backup = disk.root.appendingPathComponent("safety.sqlite")
        try RepairBackup.create(from: disk.database, at: backup)
        let copy = try Store(at: backup, access: .readOnly)
        XCTAssertEqual(try batch.state(in: copy), .ready)
        XCTAssertThrowsError(try RepairBackup.create(from: disk.database, at: backup))
    }

    func testRefusesChangedScopeAndProtectedCopies() async throws {
        let batch = try await fixture()
        let item = batch.entries[0]
        XCTAssertThrowsError(try RepairBatch(entries: [item, item], digest: "bad"))
        let copy = try XCTUnwrap(fake.items[item.copy])
        fake.sharedIDs.insert(item.copy)
        do { try await batch.verify(in: fake, removed: false); XCTFail("shared") } catch {}
        fake.sharedIDs.removeAll()
        fake.items[item.copy]?.asset.edited = true
        do { try await batch.verify(in: fake, removed: false); XCTFail("edited") } catch {}
        fake.items[item.copy] = copy
        fake.items[item.keep]?.asset.revision = "changed"
        do { try await batch.verify(in: fake, removed: false); XCTFail("changed") } catch {}
        fake.items[item.keep]?.asset.revision = "1"
        fake.items[item.copy]?.files[.motion] = Fixtures.original("paired.mov")
        do { try await batch.verify(in: fake, removed: false); XCTFail("different motion") } catch {}
        fake.items[item.copy] = copy
        try batch.begin(in: store)
        try batch.reject(in: store)
        XCTAssertEqual(try batch.state(in: store), .ready)
        try store.execute("UPDATE files SET successStamp='changed' WHERE successID=?", [.text(item.copy)])
        XCTAssertThrowsError(try batch.begin(in: store))
        XCTAssertNil(try store.pending())
    }
}
