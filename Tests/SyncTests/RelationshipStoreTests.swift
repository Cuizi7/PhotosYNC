import XCTest

final class RelationshipStoreTests: SyncTestCase {
    func testIncompatibleDatabaseIsPreserved() throws {
        for version in [0, 1, 2, 999] {
            let url = disk.root.appendingPathComponent("unrelated-\(version).sqlite")
            try SQLiteFixture(url).execute("CREATE TABLE unrelated(id INTEGER); PRAGMA user_version = \(version)")
            let original = try Data(contentsOf: url)
            XCTAssertThrowsError(try Store(at: url), "version \(version)")
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        let legacy = disk.root.appendingPathComponent("legacy.sqlite")
        try SQLiteFixture(legacy).loadV1("MixedRemoval")
        let original = try Data(contentsOf: legacy)
        XCTAssertThrowsError(try Store(at: legacy))
        XCTAssertEqual(try Data(contentsOf: legacy), original)
    }

    func testFileVersionIsUniqueAcrossRootsAndIndependentOfCacheReplacement() async throws {
        let child = SourceFolder(try disk.directory("a/child"))
        let url = try disk.put("a/child/p.jpg")
        let file = try SourceFile(folder: child, url: url, kind: .photo)
        let parent = try SourceFile(folder: source, url: url, kind: .photo)
        let id = try Resource(url).contentID()
        let target = fake.add("plain.jpg", id: "target")
        let imported = FileLink(path: file.fileKey, stamp: file.stamp, target: target.id, role: .still,
                                basis: .imported, content: nil)
        try store.link([imported], asset: target)
        try store.saveContent(id, key: file.fileKey, part: .original, version: "changed")
        try store.confirmContent(file.fileKey, version: file.stamp)
        XCTAssertEqual(try store.links(), [imported])
        try store.saveContent(id, key: file.fileKey, part: .original, version: file.stamp)
        try store.confirmContent(file.fileKey, version: file.stamp)
        let duplicate = FileLink(path: parent.fileKey, stamp: parent.stamp, target: "other", role: .still,
                                 basis: .visual, content: id)
        try store.link([duplicate], asset: nil)
        let changed = FileLink(path: parent.fileKey, stamp: "changed", target: "other", role: .still,
                               basis: .original, content: nil)
        try store.link([changed, changed], asset: nil)
        try await restart()
        let links = try store.links()
        XCTAssertEqual(links.count, 2)
        XCTAssertEqual(links.first { $0.stamp == file.stamp }?.content, id)
        XCTAssertTrue(links.contains(changed))
        XCTAssertEqual(try store.success(parent), target.id)
        XCTAssertEqual(try store.linkedAssets(), [target.id: target])
    }

    func testInvalidMotionFingerprintRollsBackWholeGroup() throws {
        let target = fake.add("paired.jpg", id: "target", paired: "paired.mov")
        let still = FileLink(path: "/still", stamp: "1", target: target.id, role: .still, basis: .live,
                             content: try Resource(Fixtures.original("paired.jpg")).contentID())
        let motion = FileLink(path: "/motion", stamp: "1", target: target.id, role: .motion, basis: .live,
                              content: ContentID(byteCount: 1, digest: Data([1])))
        XCTAssertThrowsError(try store.link([still, motion], asset: target))
        XCTAssertTrue(try store.links().isEmpty)
    }

    func testRejectedAndLateRemovalOnlyTransferConfirmedMembers() async throws {
        let file = try SourceFile(folder: source, url: disk.put("a/paired.mov", "paired.mov"), kind: .video)
        let old = fake.add("paired.mov", id: "A")
        let keeper = fake.add("paired.jpg", id: "B", paired: "paired.mov")
        let untouched = fake.add("plain.jpg", id: "C")
        let id = try Resource(file.url).contentID()
        let imported = FileLink(path: file.fileKey, stamp: file.stamp, target: old.id, role: .video,
                                basis: .imported, content: id)
        let other = FileLink(path: "/other", stamp: "1", target: untouched.id, role: .still, basis: .visual, content: nil)
        try store.link([imported], asset: old)
        try store.link([other], asset: untouched)
        let pair = PairRecord(identity: "pair", target: keeper.id, members: [old.id], audio: true,
                              status: .verify, candidateIDs: [old.id])
        let group = CleanupGroup(target: keeper, old: [old], evidence: .live(pair, natives: [keeper]))
        let change = Change.remove([group], natives: NativeSnapshot([keeper], library: fake), confirmingEdits: false)
        fake.result = .rejected("cancelled")
        let rejected = try await LibraryWriter(store, fake).submit(change)
        XCTAssertEqual(rejected, .rejected("cancelled"))
        XCTAssertTrue(try store.links().contains(imported))
        fake.result = nil
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.didStart = { for await _ in gate.stream {} }
        let overdue = try await LibraryWriter(store, fake, timeout: .milliseconds(200)).submit(change)
        XCTAssertEqual(overdue, .unknown)
        XCTAssertTrue(try store.links().contains(imported))
        XCTAssertEqual(try store.pending()?.0.kind, .removal)
        gate.continuation.finish()
        try await restart()
        let links = try store.links()
        let link = try XCTUnwrap(links.first { $0.path == file.fileKey })
        XCTAssertEqual(link.target, keeper.id)
        XCTAssertEqual(link.matchedID, old.id)
        XCTAssertEqual(link.content, id)
        XCTAssertEqual(try store.success(file), old.id)
        XCTAssertTrue(links.contains(other))
        XCTAssertEqual(try store.linkedAssets(), [keeper.id: keeper, untouched.id: untouched])
        XCTAssertNil(try store.pending())
    }
}
