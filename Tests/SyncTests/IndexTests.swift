import XCTest

final class IndexTests: XCTestCase {
    let fake = FakeLibrary()
    let encoder = VisualEncoder(modelURL: Fixtures.model)
    var disk: FixtureDirectory!
    var store: Store!

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        store = try Store(at: disk.database)
    }

    private func refresh(_ encoder: VisualEncoder? = nil) async throws -> (LibraryIndex, ProgressSnapshot) {
        let index = LibraryIndex(store, fake, encoder ?? self.encoder)
        var last = ProgressSnapshot()
        try await index.refresh(fake.catalog()) { last = $0 }
        return (index, last)
    }

    func testOneReadTwoResults() async throws {
        fake.add("paired.heic", id: "still")
        let (index, state) = try await refresh()
        XCTAssertEqual(state.checked, 1)
        XCTAssertEqual(index.members(of: "11111111-2222-3333-4444-555555555555").map(\.id), ["still"])
        XCTAssertEqual(fake.reads.count, 1)
        fake.reads.removeAll()
        _ = try await refresh()
        XCTAssertTrue(fake.reads.isEmpty)
    }

    func testResumeIndex() async throws {
        fake.add("plain.jpg", id: "1")
        fake.add("plain.jpg", id: "2")
        fake.denied["2"] = [.original]
        let (_, first) = try await refresh()
        XCTAssertEqual(first.checked, 2)
        XCTAssertEqual(first.retryCount, 1)
        fake.denied = [:]
        fake.reads = []
        store = nil
        store = try Store(at: disk.database)
        let index = LibraryIndex(store, fake, encoder)
        var observed: [Int] = []
        try await index.refresh(fake.catalog()) { observed.append($0.checked) }
        XCTAssertEqual(observed.first, 1)
        XCTAssertEqual(observed.last, 2)
        XCTAssertEqual(fake.reads.map(\.id), ["2"])
        fake.reads = []
        fake.items["1"]?.asset.revision = "new"
        let unavailable = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let (reused, _) = try await refresh(unavailable)
        XCTAssertTrue(reused.modelAvailable, "identical input digest must reuse the vector")
        XCTAssertEqual(fake.reads.map(\.id), ["1"])
        fake.items["1"]?.asset.revision = nil
        fake.reads = []
        _ = try await refresh()
        _ = try await refresh()
        XCTAssertEqual(fake.reads.map(\.id), ["1", "1"])
    }

    func testFailedEditKeepsOriginal() async throws {
        fake.add("paired.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.edit] = Fixtures.original("plain.jpg")
        fake.denied["edited"] = [.edit]
        _ = try await refresh()
        fake.denied = [:]
        fake.reads = []
        _ = try await refresh()
        XCTAssertEqual(fake.reads.map(\.part), [.edit])
    }

    func testIncompleteCatalog() async throws {
        fake.add("plain.jpg", id: "first")
        _ = try await refresh()
        fake.catalogFailure = SyncProblem("unauthorized")
        do { _ = try await refresh(); XCTFail("expected failure") } catch {}
        fake.catalogFailure = nil
        fake.reads = []
        fake.add("plain.jpg", id: "second")
        let missing = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let (index, state) = try await refresh(missing)
        XCTAssertFalse(index.modelAvailable)
        XCTAssertGreaterThan(state.retryCount, 0)
        XCTAssertEqual(fake.reads.map(\.id), ["second"])
    }

    func testDecodeLimitPersistsWithoutSuppressingIdentity() async throws {
        fake.add("paired.jpg", id: "large")
        for _ in 0..<2 {
            let index = LibraryIndex(store, fake, encoder, budget: 1)
            var result = ProgressSnapshot()
            try await index.refresh(fake.catalog()) { result = $0 }
            XCTAssertEqual(index.members(of: "11111111-2222-3333-4444-555555555555").count, 1)
            XCTAssertEqual(result.retryCount, 1)
        }
        XCTAssertEqual(fake.reads.count, 1)
        let (_, larger) = try await refresh()
        XCTAssertEqual(larger.retryCount, 0)
        XCTAssertEqual(fake.reads.count, 2)
    }

    func testKnownLiveIdentitySurvivesMissingVectorAndOfflineResource() async throws {
        let asset = fake.add("paired.heic", id: "still", paired: "paired.mov")
        let info = MediaInfo(kind: .photo, liveID: "exact")
        try store.saveInfo(info, key: asset.key, part: .original, version: asset.revision)
        fake.denied[asset.id] = [.original]
        let (index, state) = try await refresh()
        XCTAssertEqual(state.retryCount, 1)
        XCTAssertFalse(index.hasUnknownNative)
        XCTAssertEqual(index.members(of: "exact").map(\.id), [asset.id])
    }

    func testVisualSuccessRemainsUsableWhileIdentityReadFails() async throws {
        let asset = fake.add("plain.jpg", id: "visual")
        let file = try disk.put("copy.jpg")
        let candidate = try SourceFile(folder: SourceFolder(disk.root), url: file, kind: .photo)
        let fp = Fingerprint(width: 16, height: 16, vector: [1] + Array(repeating: 0, count: 1023), digest: Data([1]))
        try store.savePrint(fp, key: asset.key, part: .original, version: "1")
        fake.denied[asset.id] = [.original]
        let (index, _) = try await refresh()
        let same = Candidate(file: candidate, analysis: Analysis(info: MediaInfo(kind: .photo), print: fp))
        XCTAssertEqual(index.photoMatches([same]), [true])
    }
}
