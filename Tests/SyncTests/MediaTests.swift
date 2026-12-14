import AVFoundation
import ImageIO
import XCTest

enum Fixtures {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let samples = repo.appendingPathComponent("Tests/Fixtures/AdvancedDedup")
    // Xcode compiles the same target resource once for the test bundle.
    static let model = Bundle(for: MediaTests.self).url(forResource: "SSCDLarge", withExtension: "mlmodelc")!
    static let encoder = VisualEncoder(modelURL: model)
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
    }

    func testLongMotionResourceStillIdentifiesANativeLivePhoto() async throws {
        let disk = try FixtureDirectory()
        let base = try Data(contentsOf: Fixtures.original("paired.mov"))
        // The frozen v0 MOV has 100 ticks on its movie timeline.
        // Change the movie timescale, preserving tracks and the timed still sample.
        let header = try XCTUnwrap(base.range(of: Data("mvhd".utf8))).upperBound
        let id = try await Media.inspect(Fixtures.original("paired.jpg"), kind: .photo).liveID
        XCTAssertNotNil(id)
        for scale: UInt32 in [10, 9] {
            var movie = base
            withUnsafeBytes(of: scale.bigEndian) { movie.replaceSubrange(header + 12..<header + 16, with: $0) }
            let url = disk.root.appendingPathComponent("\(scale).mov")
            try movie.write(to: url)
            let duration = try await AVURLAsset(url: url).load(.duration)
            XCTAssertEqual(duration.seconds, 100 / Double(scale), accuracy: 0.0001)
            let ordinary = try await Media.inspect(url, kind: .video, progress: {})
            let native = try await Media.inspect(url, kind: .video, native: true, progress: {})
            XCTAssertEqual(ordinary.liveID, scale == 10 ? id : nil)
            XCTAssertEqual(native.liveID, id)
        }
    }

    func testMPEGProgramStreamRetainsItsAudioTrack() async throws {
        let disk = try FixtureDirectory()
        let url = disk.root.appendingPathComponent("movie.mpg")
        let fixture = Fixtures.repo.appendingPathComponent("Tests/Fixtures/PreciseTiming.mpg.lzfse")
        let movie = try NSData(contentsOf: fixture, options: []).decompressed(using: .lzfse)
        try movie.write(to: url, options: [])

        var received = false
        let source = try await Media.inspect(url, kind: .video, progress: { received = true })
        XCTAssertTrue(received)
        XCTAssertTrue(source.hasAudio)
        XCTAssertNil(source.liveID)
        let direct = try await Media.inspect(url, kind: .video)
        XCTAssertEqual(direct, source)
    }

    func testMovieInspectionRetainsMetadataWhenReportingProgress() async throws {
        for name in ["paired.mov", "above.mov", "equal.mov", "missing-time.mov"] {
            let url = Fixtures.original(name)
            let direct = try await Media.inspect(url, kind: .video)
            var received = false
            let withProgress = try await Media.inspect(url, kind: .video, progress: { received = true })
            XCTAssertEqual(withProgress, direct, name)
            XCTAssertTrue(received, name)
        }
    }

    func testMovieInspectionStopsWhenCancelledDuringProgress() async throws {
        let url = Fixtures.original("paired.mov")
        let read = Task {
            try await Media.inspect(url, kind: .video, progress: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await read.value
            XCTFail("Cancelled inspection returned a pairing result")
        } catch is CancellationError {}
    }

    func testLargeEightBitJPEGKeepsItsFingerprintAtALowerBudget() async throws {
        let disk = try FixtureDirectory()
        let url = disk.root.appendingPathComponent("wide.jpg")
        let width = 12_000, height = 2_500
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.7, alpha: 1)
        context.fill(CGRect(x: 50, y: 100, width: 5_000, height: 1_500))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))

        let encoder = Fixtures.encoder
        let generous = try await encoder.encode(url, budget: 512 << 20)
        let bounded = try await encoder.encode(url, budget: 416 << 20, previous: generous)
        XCTAssertEqual(try XCTUnwrap(bounded), try XCTUnwrap(generous))
        XCTAssertEqual(bounded?.width, width)
        XCTAssertEqual(bounded?.height, height)
    }

    func testBlockedDirectReadLeavesTheEncoderAvailableForOtherPhotos() async throws {
        let encoder = Fixtures.encoder
        let url = Fixtures.original("paired.jpg")
        let started = expectation(description: "first image is reading")
        let finished = expectation(description: "second image completes while first read is still open")
        let gate = DispatchSemaphore(value: 0)
        let stalled = Task {
            var first = true
            return try await encoder.encode(url, budget: 2 << 30, directSource: true) {
                guard first else { return }
                first = false
                started.fulfill()
                _ = gate.wait(timeout: .now() + 8)
            }
        }
        await fulfillment(of: [started], timeout: 3)
        let healthy = Task {
            let result = try await encoder.encode(url, budget: 2 << 30)
            finished.fulfill()
            return result
        }
        await fulfillment(of: [finished], timeout: 4)
        gate.signal()
        let actual = try await stalled.value
        let expected = try await healthy.value
        XCTAssertTrue(Matching.covers(try XCTUnwrap(actual), source: try XCTUnwrap(expected)))
    }

    func testConcurrentImagesShareTheBudgetAndCanRetryAfterRelease() async throws {
        let encoder = Fixtures.encoder
        let url = Fixtures.samples.appendingPathComponent("images/cc-04-1/IMG_0001.jpg")
        let budget = 24 << 20 // Fits one full image but not two.
        let (checkpoints, progress) = AsyncStream<DispatchSemaphore>.makeStream()
        let remote = Task {
            defer { progress.finish() }
            return try await encoder.encode(url, budget: budget, directSource: true) {
                let resume = DispatchSemaphore(value: 0)
                progress.yield(resume)
                if resume.wait(timeout: .now() + 5) == .timedOut { XCTFail("Concurrent read deadlocked") }
            }
        }
        var busy = false
        for await resume in checkpoints {
            defer { resume.signal() }
            if busy { continue }
            do { _ = try await encoder.encode(url, budget: budget) }
            catch {
                let issue = Issue(stage: .read, path: url.path, error: error)
                XCTAssertTrue(issue.retryable)
                XCTAssertEqual(issue.code, .memoryBusy)
                busy = true
            }
        }
        let first = try await remote.value
        XCTAssertTrue(busy)
        let retry = try await encoder.encode(url, budget: budget)
        XCTAssertTrue(Matching.covers(try XCTUnwrap(retry), source: try XCTUnwrap(first)))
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
        XCTAssertFalse(cases.isEmpty)
        XCTAssertEqual(Set(cases.map(\.id)), selection.kept_case_ids)
        let paths = Dictionary(uniqueKeysWithValues: manifest.images.map { ($0.id, $0.file) })
        var features = [String: Fingerprint]()
        let encoder = Fixtures.encoder
        for id in Set(cases.flatMap { [$0.query] + $0.candidates }) {
            let url = Fixtures.samples.appendingPathComponent(try XCTUnwrap(paths[id]))
            let fp = try await encoder.encode(url, budget: 2 << 30)
            features[id] = try XCTUnwrap(fp, id)
        }
        for sample in cases {
            let query = try XCTUnwrap(features[sample.query])
            let candidates = try sample.candidates.map { try XCTUnwrap(features[$0]) }
            let similar = candidates.contains { Matching.similarity($0, query) >= 0.98 }
            let skip = candidates.contains { Matching.covers($0, source: query) }
            XCTAssertEqual(similar, sample.expected.content_result == "duplicate", sample.id)
            XCTAssertEqual(skip ? "skip" : "import", sample.expected.action, sample.id)
        }
    }
}
