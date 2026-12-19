import XCTest

func moveSource(_ root: URL, to destination: URL, file: StaticString = #filePath, line: UInt = #line) {
    do { try FileManager.default.moveItem(at: root, to: destination) }
    catch { XCTFail("Cannot simulate a source outage: \(error)", file: file, line: line) }
}

final class FixtureDirectory {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var database: URL { root.appendingPathComponent("records.sqlite") }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    func directory(_ path: String) throws -> URL {
        let dir = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func put(_ path: String, _ original: String = "plain.jpg") throws -> URL {
        let target = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Fixtures.original(original), to: target)
        return target
    }

    // The portable JPEG and MOV each embed one fixed-length pairing identifier.
    func secondPair(in folder: String) throws -> (photo: URL, movie: URL) {
        try livePair(in: folder, name: "paired", identifier: "22222222-2222-3333-4444-555555555555")
    }

    @discardableResult
    func livePair(in folder: String, name: String, identifier: String) throws -> (photo: URL, movie: URL) {
        func copy(_ ext: String) throws -> URL {
            let url = try put(folder + "/" + name + "." + ext, "paired." + ext)
            var data = try Data(contentsOf: url)
            let range = try XCTUnwrap(data.range(of: Data("11111111-2222-3333-4444-555555555555".utf8)))
            XCTAssertEqual(range.count, identifier.utf8.count)
            data.replaceSubrange(range, with: identifier.utf8)
            try data.write(to: url)
            return url
        }
        return try (copy("jpg"), copy("mov"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

// A disposable source tree and store with an independent simulated Photos library.
class SyncTestCase: XCTestCase {
    var disk: FixtureDirectory!
    var store: Store!
    var source: SourceFolder!
    var other: SourceFolder!
    let fake = FakeLibrary()
    let encoder = Fixtures.encoder
    private var closed: XCTestExpectation!

    override func setUpWithError() throws {
        disk = try FixtureDirectory()
        source = SourceFolder(try disk.directory("a"))
        other = SourceFolder(try disk.directory("b"))
        try open()
        try store.setSources([source, other])
    }

    private func open() throws {
        let finished = XCTestExpectation(description: "store closed")
        closed = finished
        store = try Store(at: disk.database) { finished.fulfill() }
    }

    private func close() async {
        guard store != nil else { return }
        store = nil
        await fulfillment(of: [closed], timeout: 3)
    }

    func restart() async throws {
        await close()
        try open()
    }

    func smallerJPEG(_ name: String) throws -> URL {
        let file = try disk.put("small-\(name)", name)
        var bytes = try Data(contentsOf: file)
        let frame = try XCTUnwrap(bytes.range(of: Data([0xff, 0xc0, 0, 17, 8, 0, 16, 0, 16])))
        bytes[frame.upperBound - 1] = 15
        bytes[frame.upperBound - 3] = 15
        try bytes.write(to: file)
        return file
    }

    // Distinct originals with previously analysed visual inputs. Adjacent scores
    // are 0.989, but the two endpoints score only 0.955.
    func putSimilarityChain(_ original: String) async throws {
        let info = try await Media.inspect(Fixtures.original(original), kind: .photo)
        for (i, name) in ["a.jpg", "b.jpg", "c.jpg"].enumerated() {
            let url = try disk.put("a/" + name, original)
            let marker = Data([UInt8(i)])
            try (Data(contentsOf: url) + marker).write(to: url)
            let file = try SourceFile(folder: source, url: url, kind: .photo)
            let angle = Float(i) * 0.15
            let vector = [cos(angle), sin(angle)] + Array(repeating: Float(0), count: 1022)
            let fp = Fingerprint(width: 100 + i, height: 100 + i, vector: vector, digest: marker)
            try store.saveInfo(info, key: file.fileKey, part: .original, version: file.stamp)
            try store.savePrint(fp, key: file.fileKey, part: .original, version: file.stamp)
        }
    }

    override func tearDown() async throws {
        await close()
        disk = nil
    }

    func scan(_ folders: [SourceFolder]? = nil, budget: Int = 2 << 30,
              timeout: Duration = .seconds(60), report: (RoundResult) -> Void = { _ in }) async -> RoundResult {
        await SyncRound(store: store, library: fake, encoder: encoder, budget: budget, writeTimeout: timeout)
            .run(sources: folders ?? [source], report: report)
    }

    func clean(_ groups: [CleanupGroup], confirmingEdits: Bool = false, timeout: Duration = .seconds(60)) async -> RoundResult {
        let click = RunPermit(id: UUID().uuidString, cleanup: groups, confirmingEdits: confirmingEdits, submittedRemoval: {}) { _, _ in }
        return await SyncRound(store: store, library: fake, encoder: encoder, permit: click, writeTimeout: timeout)
            .run(sources: [])
    }
}
