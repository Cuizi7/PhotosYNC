import SQLite3
import XCTest

final class MigrationFileTests: XCTestCase {
    private var disk: FixtureDirectory!
    private var legacy: OpaquePointer!
    private var source: URL { disk.root.appendingPathComponent("legacy.sqlite") }
    private var output: URL { disk.database }

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        XCTAssertEqual(sqlite3_open(source.path, &legacy), SQLITE_OK)
        let sql = try String(contentsOf: Fixtures.repo.appendingPathComponent("Tests/Fixtures/LegacySync-v1.sql"), encoding: .utf8)
        try exec(sql + "\nPRAGMA journal_mode=WAL; INSERT INTO settings VALUES('paused','1');")
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(legacy, sql, nil, nil, nil) == SQLITE_OK else { throw StorageError("旧库测试输入无效") }
    }

    override func tearDown() {
        sqlite3_close(legacy)
        disk = nil
    }

    private func enableFolder() throws -> SourceFolder {
        let folder = SourceFolder(try disk.directory("source"))
        try exec("""
            INSERT INTO sources VALUES('\(folder.id)','\(folder.id)',1,0);
            INSERT INTO settings VALUES('activated','1');
            """)
        return folder
    }

    private func skipped(_ url: URL, in folder: SourceFolder, reason: String, liveID: String? = nil) throws {
        let kind = try XCTUnwrap(MediaKind.of(url))
        let file = try SourceFile(folder: folder, url: url, kind: kind)
        try exec("INSERT INTO files VALUES('\(folder.id)','\(file.relativePath)','\(file.stamp)','\(reason)',NULL,NULL)")
        if let liveID {
            try exec("""
                INSERT INTO analysis VALUES('\(file.fileKey)','original','info','\(file.stamp)','sscd320-v1',
                    CAST('{"kind":"\(kind.rawValue)","liveID":"\(liveID)","hasAudio":true}' AS BLOB),NULL,NULL,NULL);
                """)
        }
    }

    func testUnrelatedNotificationDoesNotAbortStablePreview() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "unrelated")
        fake.items["unrelated"]?.asset.revision = nil
        try disk.put("source/unrelated.mov", "above.mov")
        let equivalent = try disk.put("elsewhere/same.jpg")
        fake.onRead = { [weak fake] id, _ in
            fake?.items[id]?.files[.original] = equivalent
        }
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(fake.reads.isEmpty)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.inspection?.proposed.count, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testUndatedTargetChangeStillBlocksARecoveredSkip() async throws {
        let folder = try enableFolder()
        let url = try disk.put("source/copy.jpg")
        try skipped(url, in: folder, reason: "原件内容相同")
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "undated")
        fake.items["undated"]?.asset.revision = nil
        fake.onRead = { [weak fake] id, _ in fake?.items[id]?.files[.original] = url }
        do {
            let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
            XCTAssertFalse(report.ready)
        } catch is StaleAsset {}
        XCTAssertFalse(fake.reads.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testEmptyReadableSourceIsReportedWithoutBlocking() async throws {
        let folder = try enableFolder()
        let empty = folder.root.appendingPathComponent("empty.jpg")
        try Data().write(to: empty)
        let report = try await Migration.preview(source: source, output: output,
                                                 library: FakeLibrary(), encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.inspection?.invalidSources, [empty.path])
    }

    func testUnreadableSourceIsNotReportedAsMalformedMedia() async throws {
        _ = try enableFolder()
        let url = try disk.put("source/locked.jpg")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        let report = try await Migration.preview(source: source, output: output,
                                                 library: FakeLibrary(), encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.inspection?.invalidSources, [])
    }

    func testUnresolvedLibraryChangeStillBlocksMigration() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "unstable")
        fake.readFailure = StaleAsset()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testIncompleteLibraryOnlyLiveReviewBlocksMigration() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.add("paired.mov", id: "single")
        fake.onPlayback = { throw StaleAsset() }
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testTransientLibraryFailurePastDiagnosticLimitStillBlocks() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        for i in 0...100 { fake.add("plain.jpg", id: String(format: "%03d", i)) }
        fake.readFailure = MediaError.overBudget
        fake.onRead = { [weak fake] id, _ in
            if id == "099" { fake?.readFailure = SyncProblem("offline") }
        }
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSwitchRecomputesRecoveredMatchRatherThanReusingItsOwnAlias() async throws {
        try await verifyUndatedTargetChange(initial: .original)
    }

    func testSameVisualMatchCannotHideChangedUndatedOriginalAtCutover() async throws {
        try await verifyUndatedTargetChange(initial: .visual)
    }

    private func verifyUndatedTargetChange(initial: LinkBasis) async throws {
        let folder = try enableFolder()
        try skipped(disk.put("source/old.jpg"), in: folder, reason: "原件内容相同")
        sqlite3_close(legacy)
        legacy = nil
        let fake = FakeLibrary()
        fake.reportsSizes = false
        fake.add("plain.jpg", id: "old")
        fake.items["old"]?.asset.revision = nil
        if initial == .visual {
            let previous = try disk.put("other/previous.jpg")
            try (Data(contentsOf: previous) + Data([3, 4])).write(to: previous)
            fake.items["old"]?.files[.original] = previous
        }
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.conversion.entries.first?.basis, initial)
        let changed = try disk.put("other/changed.jpg")
        try (Data(contentsOf: changed) + Data([5, 8])).write(to: changed)
        fake.items["old"]?.files[.original] = changed
        do {
            try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
            XCTFail("a change to the original was not detected at cutover")
        } catch {}
        XCTAssertThrowsError(try Store(at: source))
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testRealCatalogChangeStillAbortsPreview() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "changed")
        fake.onRead = { [weak fake] id, _ in fake?.items[id]?.asset.revision = "2" }
        do {
            _ = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
            XCTFail("accepted a changed library version")
        } catch {}
        XCTAssertFalse(fake.reads.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testInvalidNewSourceDoesNotBlockValidFilesOrGetALink() async throws {
        let folder = try enableFolder()
        let invalid = folder.root.appendingPathComponent("not-an-image.jpg")
        try Data("{\"status\":\"not media\"}".utf8).write(to: invalid)
        try disk.put("source/ok.jpg")
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.inspection?.proposed.count, 1)
        XCTAssertEqual(report.inspection?.sources.count, 2)
        XCTAssertEqual(report.inspection?.invalidSources, [invalid.path])
        XCTAssertTrue(try Store(at: output, access: .readOnly).links().isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testInvalidFileWithHistoryIsNotSilentlyAbandoned() async throws {
        let folder = try enableFolder()
        let file = folder.root.appendingPathComponent("file.jpg")
        try Data("not an image".utf8).write(to: file)
        try skipped(file, in: folder, reason: "原件内容相同")
        let report = try await Migration.preview(source: source, output: output,
                                                 library: FakeLibrary(), encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(report.inspection?.invalidSources, [])
        XCTAssertEqual(report.inspection?.blockers, ["invalidMedia"])
    }

    func testLibraryDecodeFailuresStillBlockMigration() async throws {
        _ = try enableFolder()
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "unreadable")
        fake.readFailure = MediaError.invalid
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testNewlyMatchedSameNameSkipSurvivesCutoverAndTargetRemoval() async throws {
        let folder = try enableFolder()
        let url = try disk.put("source/above.mov", "above.mov")
        try (Data(contentsOf: url) + Data([0, 1])).write(to: url)
        try skipped(url, in: folder, reason: "同名视频且无明确冲突")
        sqlite3_close(legacy)
        legacy = nil
        let fake = FakeLibrary()
        fake.add("above.mov", id: "movie")
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.conversion.relationships, 1)
        XCTAssertEqual(report.conversion.discarded, 0)
        XCTAssertEqual(report.conversion.receipts, 0)
        XCTAssertEqual(report.conversion.entries.first?.target, "movie")
        let links = try Store(at: output, access: .readOnly).links()
        XCTAssertEqual(links.map(\.basis), [.sameVideo])
        XCTAssertEqual(links.first?.content, try Resource(url).contentID())
        try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        fake.items.removeAll()
        try FileManager.default.moveItem(at: url, to: folder.root.appendingPathComponent("renamed.mov"))
        let round = SyncRound(store: try Store(at: source), library: fake, encoder: Fixtures.encoder)
        let result = await round.run(sources: [folder])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testEditedPairFoundByRealScanIsRetainedAsTwoSkips() async throws {
        let folder = try enableFolder()
        let fake = FakeLibrary()
        let edit = try disk.secondPair(in: "render")
        fake.add("paired.jpg", id: "edited", paired: "paired.mov")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.edit] = edit.photo
        fake.items["edited"]?.files[.editMotion] = edit.movie
        let pair = try disk.secondPair(in: "source")
        for url in [pair.photo, pair.movie] {
            try skipped(url, in: folder, reason: "与图库编辑版内容相同", liveID: "22222222-2222-3333-4444-555555555555")
        }
        sqlite3_close(legacy)
        legacy = nil
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.conversion.unresolved, 0)
        XCTAssertEqual(report.conversion.relationships, 2)
        XCTAssertEqual(report.conversion.objects, 1)
        XCTAssertEqual(report.conversion.receipts, 0)
        XCTAssertEqual(report.inspection?.proposed.count, 0)
        let store = try Store(at: output, access: .readOnly)
        let links = try store.links()
        XCTAssertEqual(Set(links.map(\.role)), [.still, .motion])
        XCTAssertTrue(links.allSatisfy { $0.basis == .edited && $0.target == "edited" && $0.content != nil })
        XCTAssertEqual(try store.linkedAssets()["edited"]?.edited, true)
        try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        fake.items.removeAll()
        let round = SyncRound(store: try Store(at: source), library: fake, encoder: Fixtures.encoder)
        let result = await round.run(sources: [folder])
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSimulatedDuplicateNeverBecomesARealHistoricalSkip() async throws {
        let folder = try enableFolder()
        for name in ["a.jpg", "b.jpg"] {
            try skipped(disk.put("source/" + name), in: folder, reason: "原件内容相同")
        }
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertEqual(report.inspection?.proposed.count, 1)
        XCTAssertEqual(report.conversion.relationships, 0)
        XCTAssertEqual(report.conversion.discarded, 2)
        XCTAssertTrue(try Store(at: output, access: .readOnly).links().isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testOfflinePreviewCannotSwitchOrOverwriteAndReadsWAL() async throws {
        let report = try await Migration.preview(source: source, output: output)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(try Store(at: output, access: .readOnly).setting("paused"), "1")
        do {
            _ = try await Migration.preview(source: source, output: output)
            XCTFail("overwrote output")
        } catch {}
        do {
            try await Migration.apply(source: source, output: output, library: FakeLibrary(), encoder: Fixtures.encoder)
            XCTFail("installed an offline result")
        } catch {}
        XCTAssertThrowsError(try Store(at: source))
    }

    func testPendingAndUnknownVersionStopBeforeConversion() async throws {
        for sql in ["INSERT INTO pending VALUES(1,X'1234',NULL)", "DELETE FROM pending; PRAGMA user_version=999"] {
            try exec(sql)
            do {
                _ = try await Migration.preview(source: source, output: output)
                XCTFail("unsupported input")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testVerifiedSwitchRequiresUnchangedInputAndKeepsBackup() async throws {
        sqlite3_close(legacy)
        legacy = nil
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertEqual(try Store(at: source).setting("paused"), "1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path + ".before.sqlite"))
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testLibraryContinuityFailureBlocksEvenWithoutEnabledSources() async throws {
        try exec("INSERT INTO settings VALUES('catalogIDs', 'library1' || char(10) || 'library2')")
        let fake = FakeLibrary()
        fake.add("plain.jpg", id: "other")
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertFalse(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testMediaPreviewInterceptsNewFileAndNeverCreatesAReceipt() async throws {
        let folder = try disk.directory("source")
        try disk.put("source/test.jpg")
        try exec("INSERT INTO sources VALUES('\(folder.path)','\(folder.path)',1,0); INSERT INTO settings VALUES('activated','1')")
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertEqual(report.inspection?.proposed, [SourceFolder(folder).root.appendingPathComponent("test.jpg").path:"new"])
        XCTAssertTrue(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
        XCTAssertTrue(try Store(at: output, access: .readOnly).links().isEmpty)
    }

    func testEquivalentSourcesShareOneCreationRegardlessOfWhichFinishesFirst() async throws {
        for name in ["a", "b"] {
            let root = try disk.directory(name)
            try disk.put(name + "/same.jpg")
            try exec("INSERT INTO sources VALUES('\(root.path)','\(root.path)',1,0)")
        }
        try exec("INSERT INTO settings VALUES('activated','1')")
        sqlite3_close(legacy)
        legacy = nil
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        let scan = try XCTUnwrap(report.inspection)
        XCTAssertEqual(scan.sources.count, 2)
        XCTAssertEqual(scan.proposed.count, 1)
        XCTAssertTrue(report.ready)
        XCTAssertTrue(try Store(at: output, access: .readOnly).links().isEmpty)

        // Either source may have supplied the one proposed import. Model the
        // other completion order without relying on filesystem timing.
        let other = try XCTUnwrap(scan.sources.keys.first { scan.proposed[$0] == nil })
        let url = output.appendingPathExtension("json")
        var preview = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var inspection = try XCTUnwrap(preview["inspection"] as? [String: Any])
        inspection["proposed"] = [other: "new"]
        preview["inspection"] = inspection
        try JSONSerialization.data(withJSONObject: preview).write(to: url)

        try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(try Store(at: source).links().isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testAllSourcesDisabledIsNotAContinuityFailure() async throws {
        try exec("INSERT INTO settings VALUES('activated','1')")
        let report = try await Migration.preview(source: source, output: output, library: FakeLibrary(), encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
    }

    func testStandaloneWALBackupHasNoSidecars() async throws {
        let frozen = disk.root.appendingPathComponent("standalone.sqlite")
        let backup = disk.root.appendingPathComponent("backup.sqlite")
        try DatabaseFile(source).snapshot(to: backup)
        // Model a single exported file even if SQLite created an empty
        // sidecar when it checked the original backup on this OS.
        try FileManager.default.copyItem(at: backup, to: frozen)
        XCTAssertFalse(FileManager.default.fileExists(atPath: frozen.path + "-wal"))
        let prior = try Resource(frozen).contentID()
        let result = try await Migration.preview(source: frozen, output: output)
        XCTAssertFalse(result.ready)
        XCTAssertEqual(try Resource(frozen).contentID(), prior)
        XCTAssertEqual(try Store(at: output, access: .readOnly).setting("paused"), "1")
    }

    func testPreviewCannotTakeAnInUseStoreOrAlterTheCandidate() async throws {
        let lock = try MigrationLock(source)
        defer { withExtendedLifetime(lock) {} }
        do {
            _ = try await Migration.preview(source: source, output: output)
            XCTFail("active database changed")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testRemovedLiveReceiptsAndSkippedCopySurviveWithoutPhotosOriginals() async throws {
        let folder = SourceFolder(try disk.directory("old"))
        let identity = "11111111-2222-3333-4444-555555555555"
        try exec("""
            INSERT INTO settings VALUES('activated','1');
            INSERT INTO sources VALUES('\(folder.id)','\(folder.id)',1,0);
            INSERT INTO pairs VALUES('\(identity)',CAST('{"identity":"\(identity)","target":"missing","members":[],
                "audio":true,"status":"deleted","covered":{},"revisions":{}}' AS BLOB));
            """)
        for name in ["first.jpg", "first.mov", "copy.jpg"] {
            let movie = name.hasSuffix(".mov")
            let url = try disk.put("old/" + name, movie ? "paired.mov" : "paired.jpg")
            let file = try SourceFile(folder: folder, url: url, kind: movie ? .video : .photo)
            let outcome = name == "copy.jpg" ? "'已移除的实况照片',NULL,NULL" : "NULL,'missing','\(file.stamp)'"
            try exec("""
                INSERT INTO files VALUES('\(folder.id)','\(name)','\(file.stamp)',\(outcome));
                INSERT INTO analysis VALUES('\(file.fileKey)','original','info','\(file.stamp)','sscd320-v1',
                    CAST('{"kind":"\(file.kind.rawValue)","liveID":"\(identity)","hasAudio":true}' AS BLOB),NULL,NULL,NULL);
                """)
        }
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(report.conversion.receipts, 2)
        XCTAssertEqual(report.conversion.unresolved, 0)
        XCTAssertEqual(report.inspection?.proposed.count, 0)
        let store = try Store(at: output, access: .readOnly)
        let links = try store.links()
        XCTAssertEqual(links.count, 3)
        XCTAssertTrue(links.allSatisfy { $0.content != nil && $0.target == "missing" && $0.identity == identity })
        XCTAssertEqual(links.first { $0.path.hasSuffix("/copy.jpg") }?.basis, .live)
        XCTAssertEqual(links.first { $0.role == .motion }?.basis, .imported)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testRemovedOldNameOnlySkipIsReportedAfterCompleteScan() async throws {
        let folder = SourceFolder(try disk.directory("source"))
        try exec("""
            INSERT INTO sources VALUES('\(folder.id)','\(folder.id)',1,0);
            INSERT INTO settings VALUES('activated','1');
            INSERT INTO files VALUES('\(folder.id)','lost.mov','10/12/0','同名视频且无明确冲突',NULL,NULL);
            """)
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertEqual(report.conversion.discarded, 1)
        XCTAssertEqual(report.conversion.unresolved, 0)
        XCTAssertTrue(report.ready)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testChangedInputDoesNotPassRecheck() async throws {
        let fake = FakeLibrary()
        let report = try await Migration.preview(source: source, output: output, library: fake, encoder: Fixtures.encoder)
        XCTAssertTrue(report.ready)
        try exec("UPDATE settings SET value='0' WHERE key='paused'")
        do {
            try await Migration.apply(source: source, output: output, library: fake, encoder: Fixtures.encoder)
            XCTFail("installed a stale preview")
        } catch {}
        XCTAssertThrowsError(try Store(at: source))
        XCTAssertEqual(fake.physicalWrites, 0)
    }
}
