import XCTest
import SQLite3

final class RecoveryTests: XCTestCase {
    private func input(_ disk: FixtureDirectory) throws -> SourceFile {
        let url = try disk.put("src/original.jpg")
        return try SourceFile(folder: SourceFolder(url.deletingLastPathComponent()), url: url, kind: .photo)
    }
    private func create(_ file: SourceFile) -> Change {
        .create(Import(files: [file], photo: Resource(file.url)))
    }

    func testNewStoreAndReaddedSource() async throws {
        let disk = try FixtureDirectory()
        let sentinel = try disk.put("legacy.sqlite")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sentinel.path)
        let store = try Store(at: disk.database)
        XCTAssertEqual(try store.sources(), [])
        XCTAssertThrowsError(try Store(at: disk.database))
        let file = try input(disk)
        let root = SourceFolder(file.url.deletingLastPathComponent())
        try store.setSources([root])
        let fake = FakeLibrary()
        _ = try await LibraryWriter(store, fake).submit(create(file))
        try store.setSources([])
        try store.setSources([root])
        XCTAssertEqual(try store.sources().first?.id, root.id)
        try store.record(file, skipped: "changed")
        XCTAssertEqual(try store.success(file), "created-0")
        XCTAssertThrowsError(try store.setSources([root, root]))
    }

    func testLostCompletion() async throws {
        let disk = try FixtureDirectory()
        let file = try input(disk)
        let fake = FakeLibrary()
        fake.result = .unknown
        do {
            let writer = try LibraryWriter(Store(at: disk.database), fake)
            _ = try await writer.submit(create(file))
        }
        let reopened = try LibraryWriter(Store(at: disk.database), fake)
        XCTAssertFalse(try reopened.reconcile([]))
        let wrongKind = Asset(id: "created-0", name: "", kind: .video, revision: "1")
        XCTAssertFalse(try reopened.reconcile([wrongKind]))
        _ = try? await reopened.submit(create(file))
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertTrue(try reopened.reconcile([fake.add("plain.jpg", id: "created-0")]))
        XCTAssertEqual(try reopened.store.success(file), "created-0")
    }

    func testUnknownDeleteAndDefiniteRejection() async throws {
        let disk = try FixtureDirectory()
        let fake = FakeLibrary()
        let old = fake.add("paired.jpg", id: "old")
        let target = fake.add("paired.jpg", id: "target", paired: "paired.mov")
        let pair = PairRecord(identity: "id", target: target.id, members: [old.id], audio: true, status: .verify)
        let deletion = Change.remove(old: [old], keeping: target, pair: pair)
        do {
            let writer = try LibraryWriter(Store(at: disk.database), fake)
            fake.result = .rejected("refused")
            _ = try await writer.submit(deletion)
            XCTAssertTrue(try writer.reconcile([]))
            fake.result = .unknown
            _ = try await writer.submit(deletion)
        }
        XCTAssertEqual(fake.physicalWrites, 2)
        let reopened = try LibraryWriter(Store(at: disk.database), fake)
        XCTAssertFalse(try reopened.reconcile([target]))
    }

    func testSingleWriter() async throws {
        let disk = try FixtureDirectory()
        let fake = FakeLibrary()
        let writer = try LibraryWriter(Store(at: disk.database), fake)
        let request = try create(input(disk))
        fake.didStart = { [weak fake] in
            fake?.didStart = nil
            _ = try? await writer.submit(request)
            XCTAssertEqual(try? writer.reconcile([]), false)
        }
        _ = try await writer.submit(request)
        XCTAssertEqual(fake.maximumConcurrentWrites, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testDatabaseLockedAfterSave() async throws {
        let disk = try FixtureDirectory()
        let writer = try LibraryWriter(Store(at: disk.database), FakeLibrary())
        let fake = try XCTUnwrap(writer.library as? FakeLibrary)
        let file = try input(disk)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(disk.database.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        fake.beforeCallback = { XCTAssertEqual(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK) }
        _ = try? await writer.submit(create(file))
        XCTAssertNil(try writer.store.success(file))
        sqlite3_exec(connection, "ROLLBACK", nil, nil, nil)
        XCTAssertTrue(try writer.reconcile(Array(fake.items.values.map(\.asset))))
        XCTAssertEqual(try writer.store.success(file), "created-0")
    }

    func testFutureSchema() throws {
        let disk = try FixtureDirectory()
        var db: OpaquePointer?
        sqlite3_open(disk.database.path, &db)
        sqlite3_exec(db, "PRAGMA user_version = 999", nil, nil, nil)
        sqlite3_close(db)
        XCTAssertThrowsError(try Store(at: disk.database))
    }

    func testTimeoutHoldsPhysicalSlotAndLateSuccessSettles() async throws {
        let disk = try FixtureDirectory()
        let file = try input(disk)
        let store = try Store(at: disk.database)
        let fake = FakeLibrary()
        let gate = AsyncStream<Void>.makeStream()
        fake.didStart = { for await _ in gate.stream {} }
        let writer = LibraryWriter(store, fake, timeout: .milliseconds(50))
        let fallback = Task { try await Task.sleep(for: .seconds(1)); gate.continuation.finish() }
        let result = try await writer.submit(create(file))
        XCTAssertEqual(result, .unknown)
        XCTAssertNil(try store.success(file))
        let other = LibraryWriter(store, fake)
        let unavailable = try await other.submit(create(file))
        XCTAssertEqual(unavailable, .unknown)
        XCTAssertEqual(fake.physicalWrites, 1)
        gate.continuation.finish()
        fallback.cancel()
        for _ in 0..<100 {
            if try store.success(file) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try store.success(file), "created-0")
        XCTAssertTrue(try other.reconcile([]))
    }

    func testProcessInterruption() throws {
        let key = "PHOTOSYNC_TEST_CRASH_DB"
        if let path = ProcessInfo.processInfo.environment[key] {
            let store = try Store(at: URL(fileURLWithPath: path))
            try store.begin(.create(Import(files: [], photo: Resource(Fixtures.original("plain.jpg")))))
            Darwin._exit(42)
        }
        let disk = try FixtureDirectory()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "PhotoSyncTests.RecoveryTests/testProcessInterruption", Bundle(for: Self.self).bundlePath]
        child.environment = [key: disk.database.path, "PATH": "/usr/bin:/bin", "HOME": disk.root.path]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 42)
        let writer = try LibraryWriter(Store(at: disk.database), FakeLibrary())
        XCTAssertEqual(try? writer.reconcile([]), false)
    }
}
