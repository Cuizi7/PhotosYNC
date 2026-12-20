import SQLite3
import XCTest

final class MigrationTests: XCTestCase {
    private var disk: FixtureDirectory!
    private var legacy: OpaquePointer!
    private var source: URL { disk.root.appendingPathComponent("legacy.sqlite") }

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        XCTAssertEqual(sqlite3_open(source.path, &legacy), SQLITE_OK)
        let schema = Fixtures.repo.appendingPathComponent("Tests/Fixtures/LegacySync-v1.sql")
        try insert(String(contentsOf: schema, encoding: .utf8))
        try insert("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            INSERT INTO sources VALUES('/old','/old',0,1),('/old/sub','/old/sub',1,0);
            INSERT INTO settings VALUES('paused','1');
            """)
    }

    override func tearDownWithError() throws {
        sqlite3_close(legacy)
        disk = nil
    }

    private func insert(_ sql: String) throws {
        guard sqlite3_exec(legacy, sql, nil, nil, nil) == SQLITE_OK else {
            throw StorageError(String(cString: sqlite3_errmsg(legacy)))
        }
    }

    private func convert(catalog: [Asset] = [], content: [ConversionReport.Version: ContentID] = [:],
                         originals: [String: [Part: ContentID]] = [:]) throws -> ConversionReport {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(source.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        return try Conversion.run(source: XCTUnwrap(db), into: Store(at: disk.database), catalog: catalog, content: content,
                                  originals: originals)
    }

    private func hash(_ key: String, _ byte: String, part: String = "original", revision: String = "8/1/0",
                      confirmed: Bool = false) throws {
        try insert("""
            INSERT INTO analysis VALUES('\(key)','\(part)','content','\(revision)','\(confirmed ? "confirmed-" : "")sha256-v1',
              NULL,8,NULL,X'\(String(repeating: byte, count: 32))')
            """)
    }

    func testReceiptsTakePrecedenceAcrossRootsAndNeverBorrowOtherVersions() throws {
        try insert("""
            INSERT INTO files VALUES('/old','sub/a.jpg','8/1/0',NULL,'id','8/1/0'),
              ('/old/sub','a.jpg','8/1/0','原件内容相同',NULL,NULL),
              ('/old','b.jpg','8/2/0','原件内容相同','gone','8/1/0'),
              ('/old','c.jpg','8/1/0','原件内容相同',NULL,NULL);
            INSERT INTO analysis VALUES('/old/clip.mov','original','videoRejection','8/1/0','photos-3302-v1',NULL,NULL,NULL,NULL);
            """)
        try hash("/old/sub/a.jpg", "01", confirmed: true)
        try hash("/old/b.jpg", "01", revision: "8/2/0")
        try hash("/old/c.jpg", "01")
        let report = try convert()
        XCTAssertEqual(report.records, 4)
        XCTAssertEqual(report.versions, 4)
        XCTAssertEqual(report.receipts, 2)
        XCTAssertEqual(report.relationships, 4)
        XCTAssertEqual(report.objects, 2)
        XCTAssertTrue(report.needsContent.isEmpty)
        XCTAssertEqual(report.entries.first { $0.outcome == .unresolved }?.target, "gone")
        XCTAssertEqual(report.unresolved, 1)
        let store = try Store(at: disk.database)
        XCTAssertEqual(try store.sources().map(\.id), ["/old/sub"])
        XCTAssertEqual(try store.setting("paused"), "1")
        let links = try store.links()
        XCTAssertNil(links.first { $0.target == "gone" }?.content)
        XCTAssertEqual(links.filter { $0.basis == .imported }.count, 2)
        XCTAssertEqual(links.filter { $0.target == "id" }.count, 3)
        var rejected = false
        try store.execute("SELECT 1 FROM analysis WHERE kind='videoRejection' AND rule='photos-3302-v1'") { _ in rejected = true }
        XCTAssertTrue(rejected)
    }

    func testCacheOnlyAndNameOnlyNeverInventTargetsAndMissingHashBlocks() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.mov','8/1/0','同名视频且无明确冲突',NULL,NULL),
              ('/old','b.jpg','8/1/0','原件内容相同',NULL,NULL),
              ('/old','c.jpg','8/1/0','原件内容相同',NULL,NULL);
            INSERT INTO analysis VALUES('asset:cache','original','info','8/1/0','sscd320-v1',
                CAST('{"kind":"photo","hasAudio":false}' AS BLOB),NULL,NULL,NULL);
            """)
        try hash("/old/b.jpg", "02")
        try hash("asset:cache", "02")
        try hash("/old/c.jpg", "03")
        try hash("asset:bare", "03")
        let report = try convert()
        XCTAssertEqual(report.unresolved, 2)
        XCTAssertEqual(report.discarded, 0)
        XCTAssertEqual(report.relationships, 1)
        XCTAssertEqual(try Store(at: disk.database).links().map(\.target), ["cache"])
        XCTAssertEqual(report.entries.first { $0.path == "/old/c.jpg" }?.candidates, ["bare"])
        XCTAssertEqual(report.needsContent.first?.path, "/old/a.mov")
    }

    func testSupplementedHashAloneCannotProveSameName() throws {
        try insert("INSERT INTO files VALUES('/old','a.mov','8/1/0','同名视频且无明确冲突',NULL,NULL)")
        let report = try convert(content: [.init(path: "/old/a.mov", stamp: "8/1/0"):
            ContentID(byteCount: 8, digest: Data(repeating: 1, count: 32))])
        XCTAssertEqual(report.unresolved, 0)
        XCTAssertEqual(report.discarded, 1)
        XCTAssertEqual(report.relationships, 0)
    }

    func testEditedPairUsesBothOutputsOfOneTargetAndExpiresReview() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.jpg','8/1/0','与图库编辑版内容相同',NULL,NULL),
              ('/old','a.mov','8/1/0','与图库编辑版内容相同',NULL,NULL);
            INSERT INTO analysis VALUES('asset:native','original','info','8/1/0','sscd320-v1',
                CAST('{"kind":"photo","liveID":"before","hasAudio":false}' AS BLOB),NULL,NULL,NULL),
                ('asset:native','edit','info','8/1/0','sscd320-v1',
                CAST('{"kind":"photo","liveID":"live","hasAudio":false}' AS BLOB),NULL,NULL,NULL);
            INSERT INTO pairs VALUES('before',CAST('{"identity":"before","target":"native","members":["old"],"audio":false,
                "status":"deleted","covered":{},"revisions":{"native":"8/1/0"},"candidateIDs":["old"]}' AS BLOB));
            """)
        for (key, kind, byte, part) in [("/old/a.jpg", "photo", "01", "edit"), ("/old/a.mov", "video", "02", "editMotion")] {
            try insert("""
                INSERT INTO analysis VALUES('\(key)','original','info','8/1/0','sscd320-v1',
                    CAST('{"kind":"\(kind)","liveID":"live","hasAudio":false}' AS BLOB),NULL,NULL,NULL)
                """)
            try hash(key, byte)
            try hash("asset:native", byte, part: part)
        }
        let report = try convert()
        XCTAssertEqual(report.unresolved, 0)
        XCTAssertEqual(report.receipts, 0)
        XCTAssertEqual(report.relationships, 2)
        let store = try Store(at: disk.database)
        let links = try store.links()
        XCTAssertTrue(links.allSatisfy { $0.target == "native" && $0.identity == "live" && $0.basis == .edited })
        XCTAssertEqual(Set(links.map(\.role)), [.still, .motion])
        XCTAssertNil(try XCTUnwrap(store.pair("before")).candidateIDs)
    }

    func testOriginalLiveComponentsStayWithTheirIndividualTargets() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.heic','8/1/0','原件内容相同',NULL,NULL),
              ('/old','b.mov','8/1/0','原件内容相同',NULL,NULL);
            """)
        for (key, kind) in [("/old/a.heic", "photo"), ("/old/b.mov", "video"),
                            ("asset:a", "photo"), ("asset:b", "photo")] {
            try insert("""
                INSERT INTO analysis VALUES('\(key)','original','info','8/1/0','sscd320-v1',
                  CAST('{"kind":"\(kind)","liveID":"common","hasAudio":false}' AS BLOB),NULL,NULL,NULL)
                """)
        }
        try hash("asset:a", "01")
        // The v1 scanner never needed a download of the missing half.
        try hash("asset:b", "03")
        try hash("asset:b", "04", part: "motion")
        try hash("/old/a.heic", "01")
        try hash("/old/b.mov", "04")
        let report = try convert(catalog: [Asset(id: "a", name: "a.heic", kind: .photo, revision: "8/1/0",
                                                  live: true, parts: [.original, .motion])])
        XCTAssertEqual(report.unresolved, 0)
        XCTAssertEqual(report.objects, 2)
        let store = try Store(at: disk.database)
        let links = try store.links()
        XCTAssertEqual(links.first { $0.role == .still }?.target, "a")
        XCTAssertEqual(links.first { $0.role == .motion }?.target, "b")
        XCTAssertTrue(links.allSatisfy { $0.basis == .original && $0.identity == "common" })
        XCTAssertNil(try store.pair("common"))
    }

    func testBareVideoHashNeedsMatchingCatalogRevisionAndRole() throws {
        for (index, id) in ["valid", "changed", "still", "absent"].enumerated() {
            let path = id + ".mov"
            try insert("INSERT INTO files VALUES('/old','\(path)','8/1/0','原件内容相同',NULL,NULL)")
            try hash("/old/" + path, "0\(index)")
            try hash("asset:" + id, "0\(index)")
        }
        let report = try convert(catalog: [
            Asset(id: "valid", name: "", kind: .video, revision: "8/1/0"),
            Asset(id: "changed", name: "", kind: .video, revision: "different"),
            Asset(id: "still", name: "", kind: .photo, revision: "8/1/0")
        ])
        XCTAssertEqual(try Store(at: disk.database).links().map(\.target), ["valid"])
        XCTAssertEqual(report.unresolved, 3)
        XCTAssertEqual(report.discarded, 0)
        XCTAssertEqual(report.needsOriginal, ["changed": [.original]])
    }

    func testUnconfirmedImportCannotProveAnotherSkipOrReviveOldPairCoverage() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.mov','8/1/0',NULL,'receipt','8/1/0'),
              ('/old','b.mov','8/1/0','原件内容相同',NULL,NULL),
              ('/old','clip.mov','8/1/0','已有对应实况照片',NULL,NULL);
            INSERT INTO pairs VALUES('live',CAST('{"identity":"live","target":"native","members":[],
                "audio":true,"status":"complete","covered":{"/old/clip.mov":"8/1/0"},"revisions":{"native":"old"}}' AS BLOB));
            """)
        try hash("/old/a.mov", "01")
        try hash("/old/b.mov", "01")
        try hash("asset:native", "02", part: "motion", revision: "new")
        let report = try convert(catalog: [
            Asset(id: "receipt", name: "", kind: .video, revision: "v"),
            Asset(id: "native", name: "", kind: .photo, revision: "new", live: true, parts: [.original, .motion])
        ])
        XCTAssertEqual(report.receipts, 1)
        XCTAssertEqual(report.relationships, 1)
        XCTAssertEqual(report.needsOriginal["receipt"], [.original])
        XCTAssertTrue(report.needsContent.contains(.init(path: "/old/clip.mov", stamp: "8/1/0")))
        XCTAssertNil(try Store(at: disk.database).links().first?.content)
    }

    func testVerifiedOriginalReconcilesUnconfirmedReceiptAndMatchingCopy() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.mov','8/1/0',NULL,'receipt','8/1/0'),
              ('/old','b.mov','8/1/0','原件内容相同',NULL,NULL);
            """)
        try hash("/old/a.mov", "01")
        try hash("/old/b.mov", "01")
        let original = ContentID(byteCount: 8, digest: Data(repeating: 1, count: 32))
        let report = try convert(catalog: [Asset(id: "receipt", name: "", kind: .video, revision: "v")],
                                 originals: ["receipt": [.original: original]])
        XCTAssertEqual(report.relationships, 2)
        XCTAssertEqual(report.unresolved, 0)
        XCTAssertTrue(report.needsOriginal.isEmpty)
    }

    func testRemovedPairSourceEvidenceCannotProveAnOriginalOrADifferentFile() throws {
        try insert("""
            INSERT INTO pairs VALUES('pair',CAST('{"identity":"pair","target":"gone","members":[],
                "audio":true,"status":"deleted","covered":{},"revisions":{}}' AS BLOB));
            INSERT INTO files VALUES('/old','a.jpg','8/1/0',NULL,'gone','8/1/0'),
              ('/old','a.mov','8/1/0',NULL,'gone','8/1/0'),
              ('/old','other.jpg','8/1/0','已移除的实况照片',NULL,NULL),
              ('/old','same.jpg','8/1/0','原件内容相同',NULL,NULL);
            """)
        for (name, kind) in [("a.jpg","photo"), ("a.mov","video"), ("other.jpg","photo"), ("same.jpg","photo")] {
            try insert("""
                INSERT INTO analysis VALUES('/old/\(name)','original','info','8/1/0','sscd320-v1',
                  CAST('{"kind":"\(kind)","liveID":"pair","hasAudio":true}' AS BLOB),NULL,NULL,NULL);
                """)
        }
        try hash("/old/other.jpg", "02")
        try hash("/old/same.jpg", "01")
        let report = try convert(content: [
            .init(path: "/old/a.jpg", stamp: "8/1/0"): ContentID(byteCount: 8, digest: Data(repeating: 1, count: 32)),
            .init(path: "/old/a.mov", stamp: "8/1/0"): ContentID(byteCount: 8, digest: Data(repeating: 2, count: 32))
        ])
        XCTAssertEqual(report.receipts, 2)
        XCTAssertEqual(report.unresolved, 2)
        let links = try Store(at: disk.database).links()
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { $0.basis == .imported && $0.content != nil })
    }

    func testDisagreeingUnconfirmedSourceCannotEraseReceiptOrProveAlias() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.mov','8/1/0',NULL,'receipt','8/1/0'),
              ('/old','b.mov','8/1/0','原件内容相同',NULL,NULL);
            """)
        try hash("/old/a.mov", "02")
        try hash("/old/b.mov", "02")
        try hash("asset:receipt", "01")
        let report = try convert()
        XCTAssertEqual(report.unresolved, 1)
        XCTAssertEqual(report.receipts, 1)
        let links = try Store(at: disk.database).links()
        XCTAssertEqual(links.map(\.target), ["receipt"])
        XCTAssertNil(links.first?.content)
    }

    func testSplitEditedOutputsAndConflictingReceiptsBlock() throws {
        try insert("""
            INSERT INTO files VALUES('/old','a.jpg','8/1/0','与图库编辑版内容相同',NULL,NULL),
              ('/old','a.mov','8/1/0','与图库编辑版内容相同',NULL,NULL),
              ('/old','sub/b.jpg','8/1/0',NULL,'one','8/1/0'),
              ('/old/sub','b.jpg','8/1/0',NULL,'two','8/1/0');
            """)
        for (key, kind, byte, part) in [("/old/a.jpg", "photo", "01", "edit"), ("/old/a.mov", "video", "02", "editMotion")] {
            try insert("""
                INSERT INTO analysis VALUES('\(key)','original','info','8/1/0','sscd320-v1',
                    CAST('{"kind":"\(kind)","liveID":"live","hasAudio":false}' AS BLOB),NULL,NULL,NULL)
                """)
            try hash(key, byte)
            try hash("asset:" + byte, byte, part: part)
        }
        let report = try convert()
        XCTAssertEqual(report.unresolved, 3)
        XCTAssertEqual(report.relationships, 0)
        XCTAssertEqual(report.discarded, 0)
    }

    func testDirectVisualCoverageDoesNotPromoteTheSkippedPicture() throws {
        try insert("""
            INSERT INTO files VALUES('/old','b.jpg','8/1/0','视觉匹配且尺寸覆盖',NULL,NULL),
              ('/old','c.jpg','8/1/0','视觉匹配且尺寸覆盖',NULL,NULL);
            INSERT INTO analysis VALUES('asset:winner','original','info','8/1/0','sscd320-v1',
                CAST('{"kind":"photo","hasAudio":false}' AS BLOB),NULL,NULL,NULL);
            """)
        for (key, angle, size, byte) in [("asset:winner", 0.0, 100, "01"), ("/old/b.jpg", 0.15, 90, "02"),
                                         ("/old/c.jpg", 0.30, 80, "03")] {
            try hash(key, byte)
            var vector = [Float](repeating: 0, count: 1024)
            vector[0] = Float(cos(angle))
            vector[1] = Float(sin(angle))
            let hex = vector.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
            try insert("""
                INSERT INTO analysis VALUES('\(key)','original','vector','8/1/0','sscd320-v1',
                    X'\(hex)',\(size),\(size),zeroblob(32))
                """)
        }
        let report = try convert()
        XCTAssertEqual(report.relationships, 1)
        XCTAssertEqual(report.receipts, 0)
        let store = try Store(at: disk.database)
        XCTAssertEqual(try store.links().first?.path, "/old/b.jpg")
        XCTAssertEqual(try store.representative("winner")?.original?.width, 100)
    }

    func testOnlyCompletedLiveCleanupTransfersOwnershipAndKeepsOriginalReceipt() throws {
        try insert("""
            INSERT INTO files VALUES('/old','before.jpg','8/1/0',NULL,'before','8/1/0'),
              ('/old','pending.jpg','8/1/0',NULL,'pending','8/1/0');
            INSERT INTO pairs VALUES('finished',CAST('{"identity":"finished","target":"keeper","members":["before"],
                "audio":false,"status":"deleted","covered":{},"revisions":{"keeper":"v"},"candidateIDs":[],"details":{}}' AS BLOB)),
              ('review',CAST('{"identity":"review","target":"new","members":["pending"],
                "audio":false,"status":"verify","covered":{},"revisions":{},"candidateIDs":["pending"]}' AS BLOB));
            """)
        try hash("/old/before.jpg", "01", confirmed: true)
        try hash("/old/pending.jpg", "02", confirmed: true)
        let report = try convert()
        XCTAssertEqual(report.receipts, 2)
        XCTAssertEqual(report.unresolved, 0)
        let store = try Store(at: disk.database)
        let links = try store.links()
        XCTAssertEqual(links.first { $0.matchedID == "before" }?.target, "keeper")
        XCTAssertNil(try store.linkedAssets()["before"])
        XCTAssertNil(try store.representative("before"))
        XCTAssertEqual(links.first { $0.matchedID == "pending" }?.target, "pending")
        XCTAssertNil(try store.pair("review")?.candidateIDs)
    }

    func testVersionedPairCoverageAndUpgradeHistorySurviveReopening() throws {
        let winner = ContentID(byteCount: 8, digest: Data(repeating: 3, count: 32))
        let old = ContentID(byteCount: 8, digest: Data(repeating: 4, count: 32))
        let upgrade = PhotoUpgrade(winner: winner, old: ["small": old])
        let payload = try JSONEncoder().encode(upgrade).map { String(format: "%02x", $0) }.joined()
        try insert("""
            INSERT INTO files VALUES('/old','clip.mov','8/1/0','已有对应实况照片',NULL,NULL);
            INSERT INTO pairs VALUES('live',CAST('{"identity":"live","target":"native","members":[],
                "audio":true,"status":"complete","covered":{"/old/clip.mov":"8/1/0"},"revisions":{"native":"v"}}' AS BLOB));
            INSERT INTO analysis VALUES('asset:large','original','upgrade',NULL,'upgrade-v1',X'\(payload)',NULL,NULL,NULL);
            """)
        try hash("asset:native", "01", part: "motion", revision: "v")
        let report = try convert()
        XCTAssertEqual(report.unresolved, 0)
        let store = try Store(at: disk.database)
        XCTAssertEqual(try store.upgrades()["large"], upgrade)
        XCTAssertEqual(try store.links().first?.role, .motion)
        XCTAssertEqual(try store.links().first?.target, "native")
        XCTAssertEqual(try store.links().first?.basis, .live)
    }

    func testLargeOfflineHistoryIndexesContentAcrossRoots() throws {
        try insert("""
            BEGIN;
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<10000)
            INSERT INTO files SELECT '/old','sub/'||i||'.jpg','8/1/0',NULL,'asset-'||i,'8/1/0' FROM n;
            INSERT INTO files SELECT '/old/sub',substr(relativePath,5),stamp,'原件内容相同',NULL,NULL FROM files;
            INSERT INTO analysis SELECT '/old/'||relativePath,'original','content',stamp,'confirmed-sha256-v1',
                NULL,8,NULL,randomblob(32) FROM files WHERE successID IS NOT NULL;
            INSERT INTO files SELECT '/old','copy/'||relativePath,stamp,'原件内容相同',NULL,NULL
                FROM files WHERE successID IS NOT NULL;
            INSERT INTO analysis SELECT '/old/copy/'||substr(key,6),representation,kind,revision,rule,payload,width,height,digest
                FROM analysis;
            COMMIT;
            """)
        let report = try convert()
        XCTAssertEqual(report.records, 30000)
        XCTAssertEqual(report.versions, 20000)
        XCTAssertEqual(report.relationships, 20000)
        XCTAssertEqual(report.receipts, 10000)
        XCTAssertEqual(report.objects, 10000)
        XCTAssertEqual(report.unresolved, 0)
        XCTAssertEqual(report.discarded, 0)
    }
}
