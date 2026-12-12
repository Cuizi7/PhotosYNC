import XCTest

enum Fixtures {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let samples = repo.appendingPathComponent("Tests/Fixtures/AdvancedDedup")
    static let model = repo.appendingPathComponent("Sources/PhotoSyncCore/Resources/AdvancedDedup/SSCDLarge.mlpackage")
    static func original(_ name: String) -> URL {
        repo.appendingPathComponent("Tests/Fixtures/LivePhotoPortable/media/\(name)")
    }
}

final class MediaTests: XCTestCase {
    func testFrozenPairs() async throws {
        let motion = try await Media.inspect(Fixtures.original("paired.mov"), kind: .video)
        XCTAssertTrue(motion.hasAudio)
        for name in ["paired.heic", "paired.jpg"] {
            let still = try await Media.inspect(Fixtures.original(name), kind: .photo)
            XCTAssertEqual(still.liveID, "11111111-2222-3333-4444-555555555555")
            XCTAssertEqual(motion.liveID, still.liveID)
        }
        for name in ["missing-time", "above", "below", "equal"] {
            let info = try await Media.inspect(Fixtures.original(name + ".mov"), kind: .video)
            XCTAssertNil(info.liveID)
        }
        for kind in [MediaKind.photo, .video] {
            do {
                _ = try await Media.inspect(Fixtures.original(kind == .photo ? "corrupt.heic" : "corrupt.mov"), kind: kind)
                XCTFail("Invalid media accepted")
            } catch {}
        }
        XCTAssertTrue(Media.inspectMotion(seconds: 10, native: false))
        XCTAssertFalse(Media.inspectMotion(seconds: 10.001, native: false))
        XCTAssertTrue(Media.inspectMotion(seconds: 11, native: true))
        XCTAssertTrue(Media.inspectMotion(seconds: .nan, native: false))
    }

    func testVideoEvidence() {
        let known = MediaInfo(kind: .video, camera: "Apple\n13", second: 20)
        XCTAssertTrue(Matching.sameVideo(known, MediaInfo(kind: .video)))
        XCTAssertFalse(Matching.sameVideo(known, MediaInfo(kind: .video, second: 19)))
        XCTAssertFalse(Matching.sameVideo(known, MediaInfo(kind: .video, camera: "Sony\nA")))
        XCTAssertNil(Media.captureSecond("2022-05-03T08:00:01"))
        XCTAssertEqual(Media.captureSecond("1970-01-01T08:00:01+0800"), 1)
    }

    func testDimensionsAndThreshold() {
        func image(_ w: Int, _ h: Int, _ score: Float) -> Fingerprint {
            Fingerprint(width: w, height: h, vector: [score, sqrt(1 - score * score)], digest: Data())
        }
        let source = image(2000, 1500, 1)
        XCTAssertTrue(Matching.covers(image(1500, 2000, 0.98), source: source))
        XCTAssertFalse(Matching.covers(image(2001, 1499, 1), source: source))
        XCTAssertFalse(Matching.covers(image(2000, 1500, 0.9799), source: source))
    }

    func testRealModelDecisions() async throws {
        struct Selection: Decodable { let kept_case_ids: Set<String> }
        struct Manifest: Decodable {
            struct Image: Decodable { let id, file: String }
            let images: [Image]
        }
        struct Cases: Decodable {
            struct Sample: Decodable {
                struct Expected: Decodable { let content_result, action: String }
                let id, query: String
                let candidates: [String]
                let expected: Expected
            }
            let cases: [Sample]
        }
        func load<T: Decodable>(_ name: String) throws -> T {
            try JSONDecoder().decode(T.self, from: Data(contentsOf: Fixtures.samples.appendingPathComponent(name)))
        }
        let selection: Selection = try load("active-suite.json")
        let manifest: Manifest = try load("manifest.json")
        let all: Cases = try load("expected-results.json")
        let cases = all.cases.filter { selection.kept_case_ids.contains($0.id) }
        XCTAssertEqual(cases.count, 33)
        let paths = Dictionary(uniqueKeysWithValues: manifest.images.map { ($0.id, $0.file) })
        var features = [String: Fingerprint]()
        let encoder = VisualEncoder(modelURL: Fixtures.model)
        for id in Set(cases.flatMap { [$0.query] + $0.candidates }) {
            let url = Fixtures.samples.appendingPathComponent(try XCTUnwrap(paths[id]))
            let fp = try await encoder.encode(url, budget: 2 << 30)
            features[id] = try XCTUnwrap(fp, id)
        }
        XCTAssertEqual(features.count, 42)
        for sample in cases {
            let query = try XCTUnwrap(features[sample.query])
            let candidates = try sample.candidates.map { try XCTUnwrap(features[$0]) }
            let similar = candidates.contains { Matching.similarity($0, query) >= 0.98 }
            let skip = candidates.contains { Matching.covers($0, source: query) }
            XCTAssertEqual(similar, sample.expected.content_result == "duplicate", sample.id)
            XCTAssertEqual(skip ? "skip" : "import", sample.expected.action, sample.id)
        }
    }

    func testInputReuseAndBudget() async throws {
        let encoder = VisualEncoder(modelURL: Fixtures.model)
        let url = Fixtures.original("plain.jpg")
        do {
            _ = try await encoder.encode(url, budget: 1)
            XCTFail("Budget ignored")
        } catch MediaError.overBudget {}
        let result = try await encoder.encode(url, budget: 1 << 30)
        let first = try XCTUnwrap(result)
        let sentinel = Fingerprint(width: 1, height: 1, vector: Array(repeating: 0, count: 1024), digest: first.digest)
        let second = try await encoder.encode(url, budget: 1 << 30, previous: sentinel)
        XCTAssertEqual(second?.vector, sentinel.vector)
        XCTAssertEqual(second?.width, 16)
    }
}
