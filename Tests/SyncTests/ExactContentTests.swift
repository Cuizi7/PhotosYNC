import ImageIO
import XCTest
import Photos

final class ExactContentTests: SyncTestCase {
    private func editedVideo(_ output: String = "below.mov") {
        fake.add("above.mov", id: "edited")
        fake.items["edited"]?.asset.name = "clip.mp4"
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.edit] = Fixtures.original(output)
    }

    func testEditedVideoRenamedAcrossExtensions() async throws {
        editedVideo()
        let file = try SourceFile(folder: source, url: disk.put("a/backup.mov", "below.mov"), kind: .video)
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.targets, 0)
            XCTAssertEqual(result.previous, 0)
            XCTAssertEqual(result.skipped, 1)
            XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 1)
            XCTAssertNil(try store.receipt(file))
            XCTAssertEqual(fake.physicalWrites, 0)
            try await restart()
        }
    }

    func testUnreadableEditedVideoOnlyHoldsPossibleCopy() async throws {
        editedVideo()
        fake.denied["edited"] = [.edit]
        try disk.put("a/backup.mov", "below.mov")
        try disk.put("b/plain.jpg")
        let result = await scan([source, other])
        XCTAssertEqual(result.issues.map(\.stage), [.library])
        XCTAssertEqual(fake.writes, [["plain.jpg"]])
        fake.denied.removeAll()
        let retry = await scan()
        XCTAssertEqual(retry.decisions["与图库编辑版内容相同"], 1)
        XCTAssertEqual(retry.targets, 0)
    }

    func testEditedVideoChangingDuringComparisonDefersOnlyThatVideo() async throws {
        editedVideo()
        try disk.put("a/renamed.mov", "below.mov")
        try disk.put("a/unrelated.jpg")
        fake.onRead = { [weak fake] id, part in
            if part == .edit { fake?.items[id]?.asset.revision = "new" }
        }
        let held = await scan()
        XCTAssertEqual(held.phase, .partial)
        XCTAssertTrue(held.issues.isEmpty)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertEqual(fake.writes, [["unrelated.jpg"]])
        fake.onRead = nil
        let next = await scan()
        XCTAssertEqual(next.decisions["与图库编辑版内容相同"], 1)
        XCTAssertEqual(next.targets, 0)
    }

    func testEditedVideoWithNoRevisionDoesNotBecomeImportHistory() async throws {
        editedVideo()
        fake.items["edited"]?.asset.revision = nil
        try disk.put("a/backup.mov", "below.mov")
        let same = await scan()
        XCTAssertEqual(same.skipped, 1)
        fake.items["edited"]?.files[.edit] = Fixtures.original("equal.mov")
        let different = await scan()
        XCTAssertEqual(different.targets, 1)
    }

    func testEditedVideoOutsidePersonalLibraryCannotPreventImport() async throws {
        editedVideo()
        fake.items["edited"]?.asset.inUserLibrary = false
        try disk.put("a/backup.mov", "below.mov")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
    }

    func testAmbiguousEditCannotUseWarmDigest() async throws {
        editedVideo()
        try disk.put("a/backup.mov", "below.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        try await restart()
        fake.items["edited"]?.asset.ambiguousEdit = .edit
        let ambiguous = await scan()
        XCTAssertEqual(ambiguous.skipped, 0)
        XCTAssertEqual(ambiguous.issues.map(\.stage), [.library])
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testEditedVideoCacheExpiresAndUnknownLengthsAreCompared() async throws {
        editedVideo()
        fake.reportsSizes = false
        try disk.put("a/backup.mov", "below.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        try await restart()
        fake.denied["edited"] = [.edit]
        let cached = await scan()
        XCTAssertTrue(cached.issues.isEmpty)
        XCTAssertEqual(cached.skipped, 1)
        fake.denied.removeAll()
        fake.items["edited"]?.asset.revision = "2"
        fake.items["edited"]?.files[.edit] = Fixtures.original("equal.mov")
        let changed = await scan()
        XCTAssertEqual(changed.targets, 1)
    }

    func testNewExactMatchTakesPrecedenceOverPreviousVideoRejection() async throws {
        try disk.put("a/local.mov", "above.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        let rejected = await scan()
        XCTAssertEqual(rejected.issues.map(\.diagnosticKey), ["videoRejected/3302"])
        fake.add("above.mov", id: "external")
        fake.result = nil
        let matched = await scan()
        XCTAssertEqual(matched.decisions["原件内容相同"], 1)
        XCTAssertTrue(matched.issues.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testOrdinaryMovieWithOnlyLegacyMetadataSkipsOnFirstHashBackfill() async throws {
        // The old index recognized the clip, but this system cannot parse it.
        let movie = fake.add("corrupt.mov", id: "old")
        try store.saveInfo(MediaInfo(kind: .video), key: movie.key, part: .original, version: movie.revision)
        try disk.put("a/renamed.mov", "corrupt.mov")
        try await restart()
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.phase, .complete)
            XCTAssertEqual(result.decisions["原件内容相同"], 1)
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertTrue(fake.writes.isEmpty)
        }
    }

    func testPairIdentityInLegacyMetadataSurvivesFirstHashBackfill() async throws {
        let movie = fake.add("paired.mov", id: "movie")
        let info = try await Media.inspect(Fixtures.original("paired.mov"), kind: .video)
        try store.saveInfo(info, key: movie.key, part: .original, version: movie.revision)
        try disk.put("a/clip.mov", "paired.mov")
        try disk.put("a/still.jpg", "paired.jpg")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.imported, 2)
        XCTAssertTrue(fake.items.values.contains { $0.asset.live })
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testSavedPairIdentityOutweighsReportedDurationAfterRestart() async throws {
        let movie = fake.add("paired.mov", id: "movie")
        fake.items["movie"]?.asset.duration = 11
        let url = Fixtures.original("paired.mov")
        let info = try await Media.inspect(url, kind: .video)
        try store.saveInfo(info, key: movie.key, part: .original, version: movie.revision)
        try store.saveContent(Resource(url).contentID(), key: movie.key, part: .original, version: movie.revision)
        try await restart()
        try disk.put("a/clip.mov", "paired.mov")
        try disk.put("a/still.jpg", "paired.jpg")
        let result = await scan()
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(fake.writes, [["still.jpg", "clip.mov"]])
    }

    func testDurationOnlyCopyDoesNotHideAnUnhashedPairWithTheSameBytes() async throws {
        try await checkSameLengthPair()
    }

    func testUnreadablePairedOriginalStillRequiresSourceTrackInspection() async throws {
        fake.digestOnly = { asset, _ in
            if asset.id == "paired" { throw MediaError.unavailable }
            return try Resource(Fixtures.original("paired.mov")).contentID()
        }
        try await checkSameLengthPair()
    }

    private func checkSameLengthPair() async throws {
        let movie = fake.add("paired.mov", id: "paired")
        let info = try await Media.inspect(Fixtures.original("paired.mov"), kind: .video)
        try store.saveInfo(info, key: movie.key, part: .original, version: movie.revision)
        fake.add("paired.mov", id: "second")
        fake.items["second"]?.asset.duration = 11
        try disk.put("a/clip.mov", "paired.mov")
        try disk.put("a/still.jpg", "paired.jpg")
        let result = await scan()
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(fake.writes, [["still.jpg", "clip.mov"]])
    }

    func testInterruptedVideoCheckPreservesFinishedWorkInProgressAndLog() async throws {
        for (id, name) in [("first", "above.mov"), ("second", "corrupt.mov")] {
            fake.add(name, id: id)
            fake.items[id]?.asset.duration = 45
            try disk.put("a/" + id + ".mov", name)
        }
        fake.digestOnly = { asset, _ in
            guard asset.id == "first" else { throw LibraryUnavailable(errorDescription: "unavailable") }
            return try Resource(Fixtures.original("above.mov")).contentID()
        }
        let result = await SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            var page = try await folder.list(url)
            page.files.sort { $0.name < $1.name }
            return page
        }).run(sources: [source])
        XCTAssertEqual(result.phase, .action)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.processed, 1)
        XCTAssertGreaterThanOrEqual(result.discovered, result.processed)
        XCTAssertTrue(fake.writes.isEmpty)
        try SyncLog(folder: disk.root).append(result, round: "partial", elapsed: 1)
        let data = try Data(contentsOf: disk.root.appendingPathComponent("sync.jsonl"))
        let log = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(log["processed"] as? Int, 1)
        XCTAssertEqual(log["skipped"] as? Int, 1)
    }

    func testExactOrdinaryVideosSkipEvenIfTheSystemCannotReadTheirTracks() async throws {
        fake.add("corrupt.mov", id: "unsupported")
        fake.items["unsupported"]?.asset.duration = 45
        try disk.put("a/renamed.mpg", "corrupt.mov")
        try disk.put("a/another.mov", "corrupt.mov")
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.decisions["原件内容相同"], 2)
            XCTAssertEqual(result.processed, 2)
            XCTAssertEqual(result.sources.first?.skipped, 2)
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertTrue(fake.writes.isEmpty)
        }
    }

    func testExactStandaloneMovieCanStillCompleteALivePhoto() async throws {
        fake.add("paired.mov", id: "movie")
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.processed, 2)
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(fake.items.values.filter { $0.asset.live }.count, 1)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testEditedDurationCannotRuleOutPairingOfTheOriginalMovie() async throws {
        fake.add("paired.mov", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.asset.duration = 45
        try disk.put("a/live.jpg", "paired.jpg")
        try disk.put("a/live.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(fake.items.values.filter { $0.asset.live }.count, 1)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testLivePairDoesNotDownloadUnrelatedMoviesWithUnknownSizes() async throws {
        fake.reportsSizes = false
        for key in ["one", "two"] {
            fake.add("above.mov", id: key)
            fake.items[key]?.asset.duration = 45
        }
        try disk.put("a/live.jpg", "paired.jpg")
        try disk.put("a/live.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertTrue(fake.items.values.contains { $0.asset.live })
        XCTAssertFalse(fake.reads.contains { $0.id == "one" || $0.id == "two" })
    }

    func testOrdinaryMovieBesideAPhotoStillChecksUnknownLengthCandidates() async throws {
        fake.reportsSizes = false
        fake.add("above.mov", id: "same")
        fake.items["same"]?.asset.duration = 45
        try disk.put("a/still.jpg", "paired.jpg")
        try disk.put("a/renamed.mov", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.writes, [["still.jpg"]])
    }

    func testUnknownLengthDuplicateSurvivesTrackFailureBesideAnUnrelatedPhoto() async throws {
        fake.reportsSizes = false
        for id in ["ordinary", "updated"] {
            fake.add("corrupt.mov", id: id)
            fake.items[id]?.asset.duration = 45
        }
        // A matching edited version alone cannot prove the original was a long movie.
        fake.items["updated"]?.asset.edited = true
        try disk.put("a/same.mov", "corrupt.mov")
        try disk.put("a/other.jpg")
        let reads = SourceReads()
        for _ in 0..<2 {
            let result = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertEqual(result.decisions["原件内容相同"], 1)
            XCTAssertEqual(result.processed, 2)
            XCTAssertEqual(fake.writes, [["other.jpg"]])
        }
    }

    func testMatchingLibraryStillAvoidsDownloadingUnrelatedMovies() async throws {
        fake.reportsSizes = false
        fake.add("paired.jpg", id: "still")
        fake.add("above.mov", id: "unrelated")
        fake.items["unrelated"]?.asset.duration = 45
        try disk.put("a/live.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertTrue(fake.items.values.contains { $0.asset.live })
        XCTAssertFalse(fake.reads.contains { $0.id == "unrelated" })
    }

    // 1x1 two-frame GIF. The second pixel can change without changing the first frame or the byte count.
    @discardableResult
    private func gif(_ path: String, second: UInt8 = 1) throws -> URL {
        let bytes: [UInt8] = [
            71,73,70,56,57,97, 1,0,1,0,128,0,0, 0,0,0,255,255,255,
            44,0,0,0,0,1,0,1,0,0, 2,2,68,1,0,
            44,0,0,0,0,1,0,1,0,0, 2,2,68 + 8 * second,1,0,59
        ]
        let file = disk.root.appendingPathComponent(path)
        try Data(bytes).write(to: file)
        XCTAssertEqual(CGImageSourceGetCount(try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))), 2)
        return file
    }

    func testRenamedAnimationMatchesEveryByteAndDistinguishesLaterFrames() async throws {
        fake.add("plain.jpg", id: "old")
        fake.items["old"]?.files[.original] = try gif("previous.gif")
        try gif("a/renamed.gif")
        try gif("a/different.gif", second: 0)
        let first = await scan()
        XCTAssertEqual(first.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.writes, [["different.gif"]])
        try await restart()
        fake.reads = []
        let again = await scan()
        XCTAssertEqual(again.skipped, 1)
        XCTAssertEqual(again.imported, 0)
        XCTAssertTrue(fake.reads.isEmpty)
    }

    func testExactPhotoDoesNotRequireSourceDecodingOrModel() async throws {
        fake.add("plain.jpg", id: "old")
        _ = await scan()
        try disk.put("a/renamed.jpg")
        let missing = VisualEncoder(modelURL: disk.root.appendingPathComponent("missing.mlmodelc"))
        let result = await SyncRound(store: store, library: fake, encoder: missing, budget: 1).run(sources: [source])
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertEqual(result.limited, 0)
        XCTAssertEqual(result.phase, .complete)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSameRoundAcrossRootsOnlyConfirmsOneCopyPerKind() async throws {
        for root in ["a", "b"] {
            try gif(root + "/copy-\(root).gif")
            try disk.put(root + "/clip-\(root).mov", "above.mov")
        }
        let result = await scan([source, other])
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.decisions["原件内容相同"], 2)
        XCTAssertEqual(fake.items.count, 2)
        XCTAssertEqual(fake.maximumConcurrentWrites, 1)
    }

    func testRenamedMovieMatchesBeforeFilenameHeuristic() async throws {
        fake.add("above.mov", id: "video")
        fake.items["video"]?.asset.duration = 40
        try disk.put("a/different.mov", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testExistingLiveMatchesAsAWholeButAStandaloneStillStillNeedsItsMovie() async throws {
        fake.add("paired.jpg", id: "still")
        try disk.put("a/photo.jpg", "paired.jpg")
        try disk.put("a/clip.mov", "paired.mov")
        let created = await scan()
        XCTAssertEqual(created.targets, 1)
        XCTAssertEqual(created.cleanupCount, 1)
        try disk.put("b/renamed.jpg", "paired.jpg")
        try disk.put("b/renamed.mov", "paired.mov")
        let result = await scan([other])
        XCTAssertEqual(result.decisions["原件内容相同"], 2)
        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testAnAdjustmentWithoutAnEditResourceDoesNotPreventOtherImports() async throws {
        fake.add("plain.jpg", id: "adjusted")
        fake.items["adjusted"]?.asset.edited = true
        fake.add("above.mov", id: "movie")
        fake.items["movie"]?.asset.edited = true
        try gif("a/different.gif")
        try disk.put("a/other.mov", "below.mov")
        let result = await scan()
        XCTAssertEqual(result.imported, 2)
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testOnlyOriginalResourcesSupplyExactHashesAndUnknownLengthMoviesStillMatch() async throws {
        fake.reportsSizes = false
        fake.add("plain.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.edit] = try gif("edited.gif")
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 12
        try gif("a/renamed.gif")
        try disk.put("a/other.mov", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.writes, [["renamed.gif"]], "An edit render cannot serve as exact original evidence")
    }

    func testReadFailureDoesNotProveDifferentAndOnlyBlocksPossibleMatches() async throws {
        fake.add("plain.jpg", id: "denied")
        fake.items["denied"]?.files[.original] = try gif("old.gif")
        fake.denied["denied"] = [.original]
        try gif("a/copy.gif")
        try disk.put("a/other.jpg")
        let first = await scan()
        XCTAssertEqual(first.phase, .partial)
        XCTAssertEqual(fake.writes, [["other.jpg"]])
        fake.denied = [:]
        let next = await scan()
        XCTAssertEqual(next.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testContentCacheFollowsRevisionsAndSkipsAreNotReceipts() async throws {
        fake.add("plain.jpg", id: "previous")
        fake.items["previous"]?.files[.original] = try gif("old.gif")
        try gif("a/copy.gif")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        fake.items["previous"]?.asset.revision = "new"
        fake.items["previous"]?.files[.original] = try gif("new.gif", second: 0)
        try await restart()
        let changed = await scan()
        XCTAssertEqual(changed.imported, 1)
        XCTAssertEqual(fake.writes, [["copy.gif"]])
    }

    func testSuccessfulVideoRemainsExactEvidenceAfterItsOriginalDisappears() async throws {
        try disk.put("a/first.mov", "above.mov")
        let initial = await scan()
        XCTAssertEqual(initial.imported, 1)
        fake.items.removeAll()
        try await restart()
        try disk.put("b/renamed.mov", "above.mov")
        let afterDeletion = await scan([other])
        XCTAssertEqual(afterDeletion.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testOlderUnsupportedImageIndexBackfillsOnceWithoutReimport() async throws {
        fake.add("plain.jpg", id: "old")
        fake.items["old"]?.files[.original] = try gif("previous.gif")
        try gif("a/renamed.gif")
        _ = await scan()
        try SQLiteFixture(disk.database).execute("DELETE FROM analysis WHERE kind='content'")
        try await restart()
        fake.reads = []
        let upgraded = await scan()
        XCTAssertEqual(upgraded.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.reads.count, 1)
        XCTAssertTrue(fake.writes.isEmpty)
        fake.reads = []
        let warm = await scan()
        XCTAssertEqual(warm.skipped, 1)
        XCTAssertTrue(fake.reads.isEmpty)
    }

    func testUnavailableVisionDoesNotBlockNewOrMatchingAnimations() async throws {
        fake.add("plain.jpg", id: "jpeg")
        fake.add("plain.jpg", id: "gif")
        fake.items["gif"]?.files[.original] = try gif("in-library.gif")
        try gif("a/duplicate.gif")
        try gif("a/unique.gif", second: 0)
        let missing = VisualEncoder(modelURL: disk.root.appendingPathComponent("absent.mlmodelc"))
        let result = await SyncRound(store: store, library: fake, encoder: missing).run(sources: [source])
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.writes, [["unique.gif"]])
    }

    func testKnownMovieMatchDoesNotFetchOtherUnknownLengthResources() async throws {
        fake.reportsSizes = false
        fake.add("above.mov", id: "match")
        fake.add("below.mov", id: "unrelated")
        fake.items["unrelated"]?.asset.duration = 90
        try disk.put("a/changed-name.mov", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertFalse(fake.reads.contains { $0.id == "unrelated" })
    }

    func testUndatedLiveNeverCombinesDigestsFromDifferentRevisions() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.items["live"]?.asset.revision = nil
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        fake.onRead = { [weak fake] _, part in
            if part == .motion { fake?.items["live"]?.files[.original] = Fixtures.original("plain.jpg") }
        }
        let result = await scan()
        XCTAssertNil(result.decisions["原件内容相同"])
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSourceReplacedDuringSubmitCannotPoisonTheTargetOrSuccessfulHistory() async throws {
        let initial = try gif("a/initial.gif")
        let changed = try gif("replacement.gif", second: 0)
        let replacement = try Data(contentsOf: changed) + Data([0])
        fake.didStart = {
            do { try replacement.write(to: initial, options: .atomic) }
            catch { XCTFail("Could not replace the simulated input") }
        }
        let saved = await scan()
        XCTAssertEqual(saved.imported, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
        fake.didStart = nil
        try gif("b/real-original.gif")
        try await restart()
        let retry = await scan([source, other])
        XCTAssertEqual(retry.imported, 1)
        XCTAssertEqual(fake.writes, [["initial.gif"], ["real-original.gif"]])
        XCTAssertEqual(retry.sources.first?.previous, 1)
    }

    func testZeroLengthLibraryResourceCannotBlockANonemptySource() async throws {
        fake.add("plain.jpg", id: "empty")
        let empty = disk.root.appendingPathComponent("empty.jpg")
        try Data().write(to: empty)
        fake.items["empty"]?.files[.original] = empty
        try gif("a/healthy.gif")
        let result = await scan()
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(fake.writes, [["healthy.gif"]])
    }

    func testStreamingContentSurvivesAnUnknownSizeOverTheTemporaryLimit() async throws {
        fake.reportsSizes = false
        fake.add("plain.jpg", id: "too-big")
        fake.items["too-big"]?.files[.original] = try gif("existing.gif")
        fake.readFailure = MediaError.originalTooLarge
        fake.digestOnly = { [weak self] _, _ in
            try Resource(XCTUnwrap(self?.disk.root.appendingPathComponent("existing.gif"))).contentID()
        }
        try gif("a/renamed.gif")
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.decisions["原件内容相同"], 1)
            XCTAssertTrue(fake.writes.isEmpty)
        }
        XCTAssertEqual(fake.reads.count, 1)
    }

    func testMultipleNativeTargetsRequireBothMatchesOnOneLivePhoto() async throws {
        for id in ["one", "two"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        let alteredStill = try disk.put("alternate.jpg", "paired.jpg")
        try (Data(contentsOf: alteredStill) + Data([1])).write(to: alteredStill)
        let alteredMovie = try disk.put("alternate.mov", "paired.mov")
        try (Data(contentsOf: alteredMovie) + Data([1])).write(to: alteredMovie)
        fake.items["one"]?.files[.original] = alteredStill
        fake.items["two"]?.files[.motion] = alteredMovie
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let split = await scan()
        XCTAssertNil(split.decisions["原件内容相同"])
        fake.items["two"]?.files[.motion] = Fixtures.original("paired.mov")
        fake.items["two"]?.asset.revision = "updated"
        let together = await scan(budget: 1)
        XCTAssertEqual(together.decisions["原件内容相同"], 2)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testVideoCandidateProgressAndSizeFilter() async throws {
        for id in ["first", "second"] {
            fake.add("below.mov", id: id)
            fake.items[id]?.asset.duration = 11
        }
        fake.add("paired.mov", id: "different-size")
        fake.items["different-size"]?.asset.duration = 60
        try disk.put("a/other.mov", "above.mov")
        var reported = [String]()
        let result = await scan { state in
            if state.activity.contains("核对视频原件") { reported.append(state.activity) }
        }
        XCTAssertTrue(reported.contains { $0.contains("1 / 2") })
        XCTAssertTrue(reported.contains { $0.contains("2 / 2") })
        XCTAssertFalse(fake.reads.contains { $0.id == "different-size" })
        XCTAssertEqual(result.imported, 1, "Different content of the same length must not be an exact hit")
    }

    // All three originals differ. The 15×15 file is largest in bytes.
    private func competingPhotos(reverse: Bool = false, permit: RunPermit? = nil) async throws -> RoundResult {
        let small = try smallerJPEG("plain.jpg")
        try (Data(contentsOf: small) + Data(count: 128)).write(to: source.root.appendingPathComponent("small.jpg"))
        try disk.put("a/other.jpg")
        let best = try disk.put("a/best.jpg")
        try (Data(contentsOf: best) + Data([1])).write(to: best)
        return await SyncRound(store: store, library: fake, encoder: encoder, permit: permit, listing: { folder, url in
            var page = try await folder.list(url)
            page.files.sort { reverse ? $0.name > $1.name : $0.name < $1.name }
            return page
        }).run(sources: [source])
    }

    func testReadyPhotosImportOnlyTheBestOriginal() async throws {
        let result = try await competingPhotos()
        XCTAssertEqual(fake.writes, [["best.jpg"]])
        XCTAssertEqual(result.skipped, 2)
        XCTAssertTrue(result.cleanup.isEmpty)
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.sources.first?.previous, 1)
        XCTAssertEqual(next.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testReversedListingStillChoosesTheBestPhoto() async throws {
        let result = try await competingPhotos(reverse: true)
        XCTAssertEqual(fake.writes, [["best.jpg"]])
        XCTAssertEqual(result.skipped, 2)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testSkippedMiddlePhotoCannotSuppressTheOtherEndOfASimilarityChain() async throws {
        try await putSimilarityChain("plain.jpg")
        let result = await scan()
        XCTAssertEqual(Set(fake.items.values.map(\.asset.name)), ["a.jpg", "c.jpg"])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertTrue(result.cleanup.isEmpty)
    }

    func testRejectedBestPhotoLeavesTheNextBestAvailable() async throws {
        fake.didStart = { [weak fake] in
            fake?.result = fake?.writes.last == ["best.jpg"] ? .rejected("unavailable") : nil
        }
        let result = try await competingPhotos()
        XCTAssertEqual(fake.writes, [["best.jpg"], ["other.jpg"]])
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertTrue(result.cleanup.isEmpty)
        fake.didStart = nil
        let retry = await scan()
        XCTAssertEqual(retry.cleanup.map(\.target.name), ["best.jpg"])
        XCTAssertEqual(retry.cleanup.flatMap(\.old).map(\.name), ["other.jpg"])
    }

    func testUnknownBestPhotoDoesNotAuthorizeFallbackOrSkips() async throws {
        fake.result = .unknown
        let result = try await competingPhotos()
        XCTAssertEqual(result.pending, .create)
        XCTAssertEqual(result.skipped, 0)
        try await restart()
        fake.result = nil
        let blocked = await scan()
        XCTAssertEqual(blocked.pending, .create)
        XCTAssertEqual(fake.writes, [["best.jpg"]])
    }

    func testPauseAfterFirstSaveLeavesOtherDecisionsForResume() async throws {
        let permit = RunPermit(id: "sync", cleanup: [], submittedRemoval: {}) { _, _ in }
        fake.beforeCallback = permit.stop
        let paused = try await competingPhotos(permit: permit)
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.skipped, 0)
        fake.beforeCallback = nil
        let resumed = await scan()
        XCTAssertEqual(resumed.skipped, 2)
        XCTAssertEqual(fake.writes, [["best.jpg"]])
    }

    func testDimensionsBeatEditsAndTheOriginalEditIsRetained() async throws {
        fake.add("plain.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.original] = try smallerJPEG("plain.jpg")
        try disk.put("a/larger.jpg")
        let result = await scan()
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(fake.writes, [["larger.jpg"]])
        XCTAssertTrue(fake.items["edited"]?.asset.edited == true)
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["edited"])
        try await restart()
        let resumed = await scan()
        XCTAssertEqual(resumed.cleanup, result.cleanup)
        let refused = await clean(resumed.cleanup)
        XCTAssertEqual(refused.retired, 0)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        let done = await clean(resumed.cleanup, confirmingEdits: true)
        XCTAssertEqual(done.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["edited"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.root.appendingPathComponent("larger.jpg").path))
    }

    func testEqualPixelsPreferEditedThenLargerFileAcrossRestarts() async throws {
        fake.add("plain.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        let sourceFile = try disk.put("a/larger.jpg")
        try (Data(contentsOf: sourceFile) + Data(count: 128)).write(to: sourceFile)
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.skipped, 1)
            XCTAssertTrue(fake.writes.isEmpty)
            try await restart()
        }
        fake.items["edited"]?.asset.edited = false
        fake.items["edited"]?.asset.revision = "reverted"
        let unedited = await scan()
        XCTAssertEqual(unedited.imported, 1)
        XCTAssertEqual(fake.writes, [["larger.jpg"]])
    }

    func testSmallerEditedLiveSurvivesAnExternalResolutionUpgrade() async throws {
        fake.add("paired.jpg", id: "edited", paired: "paired.mov")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.original] = try smallerJPEG("paired.jpg")
        try disk.put("a/larger.jpg", "paired.jpg")
        try disk.put("a/clip.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.conflicts, 0)
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["edited"])
        XCTAssertTrue(fake.items["edited"]?.asset.edited == true)
        let blocked = await clean(result.cleanup)
        XCTAssertEqual(blocked.retired, 0)
        let done = await clean(result.cleanup, confirmingEdits: true)
        XCTAssertEqual(done.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["edited"])
    }

    func testSameSizeEditedLiveOutranksABiggerMovie() async throws {
        fake.add("paired.jpg", id: "edited", paired: "paired.mov")
        fake.items["edited"]?.asset.edited = true
        try disk.put("a/image.jpg", "paired.jpg")
        let movie = try disk.put("a/large.mov", "paired.mov")
        try (Data(contentsOf: movie) + Data(count: 64)).write(to: movie)
        let result = await scan()
        XCTAssertEqual(result.skipped, 2)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
    }

    func testEditedRenderingStillMatchesVisuallyWithoutProvingByteEquality() async throws {
        fake.add("plain.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.original] = Fixtures.samples.appendingPathComponent("images/cc-01-1-half.jpg")
        fake.items["edited"]?.files[.edit] = Fixtures.original("plain.jpg")
        try disk.put("a/render.jpg")
        let result = await scan()
        XCTAssertEqual(result.skipped, 1)
        XCTAssertNil(result.decisions["原件内容相同"])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOnlyTheImportedUpgradeCanOfferDirectlyMatchedOldOriginals() async throws {
        for id in ["a", "b", "protected", "shared"] { fake.add("plain.jpg", id: id) }
        fake.items["protected"]?.asset.protected = true
        fake.sharedIDs.insert("shared")
        let before = await scan()
        XCTAssertTrue(before.cleanup.isEmpty)
        let winner = try disk.put("a/winner.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let preview = await scan()
        XCTAssertEqual(preview.cleanupCount, 2)
        XCTAssertEqual(fake.writes, [["winner.jpg"]])
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        fake.items["a"]?.asset.edited = true
        let stale = await clean(preview.cleanup, confirmingEdits: true)
        XCTAssertEqual(stale.retired, 0)
        fake.items["a"]?.asset.edited = false
        fake.beforeWrite = { [weak fake] in fake?.sharedIDs.insert("b") }
        let late = await clean(preview.cleanup)
        XCTAssertEqual(late.retired, 0)
        fake.beforeWrite = nil
        fake.sharedIDs.remove("b")
        let done = await clean(preview.cleanup)
        XCTAssertEqual(done.retired, 2)
        XCTAssertEqual(Set(fake.deletedIDs), ["a", "b"])
        XCTAssertTrue(fake.items["protected"] != nil && fake.items["shared"] != nil)
    }

    func testEqualResolutionCannotRetireAnEditedPhotoWhenBothVersionsGainEdits() async throws {
        fake.add("plain.jpg", id: "old")
        let largerFile = try disk.put("a/more-bytes.jpg")
        try (Data(contentsOf: largerFile) + Data([1])).write(to: largerFile)
        let prior = await scan()
        XCTAssertEqual(prior.cleanup.flatMap(\.old).map(\.id), ["old"])
        let target = try XCTUnwrap(prior.cleanup.first?.target)
        for id in ["old", target.id] {
            fake.items[id]?.asset.edited = true
            fake.items[id]?.asset.revision = "edited"
        }
        let stale = await clean(prior.cleanup, confirmingEdits: true)
        XCTAssertEqual(stale.retired, 0)
        try await restart()
        let refreshed = await scan()
        XCTAssertTrue(refreshed.cleanup.isEmpty)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testUpgradeRefreshesBothSidesAndOmitsDisappearedCopies() async throws {
        for id in ["gone", "changed", "edited"] { fake.add("plain.jpg", id: id) }
        let winner = try disk.put("a/large.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let result = await scan { [fake] state in
            guard state.stage == .completion, let id = fake.lastPlaceholder else { return }
            fake.items[id]?.asset.revision = "new"
            fake.items["gone"] = nil
            fake.items["changed"]?.asset.revision = "new"
            fake.items["edited"]?.asset.edited = true
        }
        XCTAssertEqual(result.targets, 1)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.cleanup.first?.target.revision, "new")
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["changed"])
        XCTAssertEqual(result.cleanup.first?.old.first?.revision, "new")
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testMissingUpgradeWinnerCannotAuthorizeCleanupFromCache() async throws {
        fake.add("plain.jpg", id: "old")
        let winner = try disk.put("a/large.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let preview = await scan()
        let id = try XCTUnwrap(preview.cleanup.first?.target.id)
        let result = await scan { [fake] state in
            if state.stage == .completion { fake.items[id] = nil }
        }
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertEqual(result.previous, 1)
        let stale = await clean(preview.cleanup)
        XCTAssertEqual(stale.retired, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testUpgradeChangingDuringReadWaitsForNextRoundWithoutRepeatingWrite() async throws {
        fake.add("plain.jpg", id: "old")
        let winner = try disk.put("a/large.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        fake.onRead = { [weak fake] id, _ in
            guard id == fake?.lastPlaceholder else { return }
            fake?.items[id]?.asset.revision = "changed during read"
        }
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
        fake.onRead = nil
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.cleanupCount, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testUpgradeReportsUnreadableCurrentVersionAndKeepsTheReceipt() async throws {
        fake.add("plain.jpg", id: "old")
        let winner = try disk.put("a/large.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let result = await scan { [fake] state in
            if state.stage == .completion, let id = fake.lastPlaceholder {
                fake.items[id]?.asset.revision = "new"
                fake.denied[id] = [.original]
            }
        }
        XCTAssertEqual(result.issues.map(\.stage), [.replacement])
        XCTAssertTrue(result.cleanup.isEmpty)
        fake.denied = [:]
        let next = await scan()
        XCTAssertEqual(next.previous, 1)
        XCTAssertEqual(next.cleanupCount, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testOrdinaryUpgradeRechecksTheSavedTargetEvenWithAnUnchangedCatalog() async throws {
        fake.add("plain.jpg", id: "old")
        let winner = try disk.put("a/winner.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let preview = await scan()
        let target = try XCTUnwrap(preview.cleanup.first?.target)
        let replacement = try disk.put("same-length.jpg")
        try (Data(contentsOf: replacement) + Data([2])).write(to: replacement)
        fake.items[target.id]?.files[.original] = replacement
        let refused = await clean(preview.cleanup)
        XCTAssertEqual(refused.retired, 0)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        fake.items[target.id] = nil
        let next = await scan()
        XCTAssertTrue(next.cleanup.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testMixedCleanupRechecksAllGroupsAndRequiresSeparateEditConfirmation() async throws {
        fake.add("plain.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.original] = try smallerJPEG("plain.jpg")
        let sourceJPEG = try disk.put("a/larger.jpg")
        // These synthetic paired originals have different content from the ordinary source.
        let pair = try disk.secondPair(in: "second")
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.items["live"]?.files = [.original: pair.photo, .motion: pair.movie]
        fake.add("paired.mov", id: "movie")
        fake.items["movie"]?.files[.original] = pair.movie
        let editedSource = try Data(contentsOf: Fixtures.samples.appendingPathComponent("images/cc-01-1-half.jpg"))
        // Give the unrelated Live Photo a different image while retaining its pairing EXIF data.
        let header = try Data(contentsOf: pair.photo)
        var bytes = editedSource
        bytes.insert(contentsOf: header[20..<168], at: 20)
        try bytes.write(to: pair.photo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceJPEG.path))
        let preview = await scan()
        XCTAssertEqual(preview.cleanup.count, 2)
        let blocked = await clean(preview.cleanup)
        XCTAssertEqual(blocked.retired, 0)
        fake.sharedIDs.insert("movie")
        let stale = await clean(preview.cleanup, confirmingEdits: true)
        XCTAssertEqual(stale.retired, 0)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        fake.sharedIDs.removeAll()
        let done = await clean(preview.cleanup, confirmingEdits: true)
        XCTAssertEqual(done.retired, 2)
        XCTAssertEqual(Set(fake.deletedIDs), ["edited", "movie"])
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testLostOrdinaryCleanupReplyNeverResubmitsOrPermitsNewWrites() async throws {
        fake.add("plain.jpg", id: "old")
        let file = try disk.put("a/larger.jpg")
        try (Data(contentsOf: file) + Data([1])).write(to: file)
        let preview = await scan()
        XCTAssertEqual(preview.cleanupCount, 1)
        fake.result = .unknown
        let pending = await clean(preview.cleanup)
        XCTAssertEqual(pending.pending, .removal)
        fake.items["old"] = nil
        fake.result = nil
        try await restart()
        try disk.put("a/new.mov", "above.mov")
        let next = await scan()
        XCTAssertEqual(next.pending, .removal)
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testOneChangedPredecessorDoesNotHideAStillValidSiblingOnRescan() async throws {
        for id in ["a", "b"] { fake.add("plain.jpg", id: id) }
        let file = try disk.put("a/larger.jpg")
        try (Data(contentsOf: file) + Data([2])).write(to: file)
        let preview = await scan()
        XCTAssertEqual(preview.cleanupCount, 2)
        fake.items["a"]?.asset.revision = "replaced"
        fake.items["a"]?.files[.original] = try gif("replaced.gif")
        let refreshed = await scan()
        XCTAssertEqual(refreshed.cleanup.flatMap(\.old).map(\.id), ["b"])
        XCTAssertFalse(refreshed.issues.isEmpty)
        let refused = await clean(preview.cleanup)
        XCTAssertEqual(refused.retired, 0)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testCleanupRetainsAnUnreviewedPhotoForLaterVerification() async throws {
        for id in ["available", "shared"] { fake.add("plain.jpg", id: id) }
        fake.sharedIDs.insert("shared")
        let winner = try disk.put("a/winner.jpg")
        try (Data(contentsOf: winner) + Data([1])).write(to: winner)
        let review = await scan()
        XCTAssertEqual(review.cleanup.flatMap(\.old).map(\.id), ["available"])
        let confirmed = await clean(review.cleanup)
        XCTAssertEqual(confirmed.retired, 1)
        try await restart()
        fake.sharedIDs.removeAll()
        let remaining = await scan()
        XCTAssertEqual(remaining.cleanup.flatMap(\.old).map(\.id), ["shared"])
        XCTAssertEqual(fake.deletedIDs, ["available"])
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testRecoveredReceiptLearnsExactHistoryFromTheActualTarget() async throws {
        let file = try gif("a/initial.gif")
        fake.result = .unknown
        let lost = await scan()
        XCTAssertEqual(lost.pending, .create)
        let id = try XCTUnwrap(fake.lastPlaceholder)
        fake.result = nil
        fake.add("plain.jpg", id: id)
        fake.items[id]?.files[.original] = file
        try await restart()
        let recovered = await scan()
        XCTAssertEqual(recovered.recovered, 1)
        fake.items[id] = nil
        try gif("b/new-name.gif")
        try await restart()
        let result = await scan([other])
        XCTAssertEqual(result.decisions["原件内容相同"], 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testLiveUpgradeListsAllDirectlyCoveredEditedAndUneditedMembersImmediately() async throws {
        let smaller = try smallerJPEG("paired.jpg")
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.items["live"]?.files[.original] = smaller
        fake.add("paired.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.items["edited"]?.files[.original] = smaller
        try disk.put("a/full.jpg", "paired.jpg")
        try disk.put("a/full.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.imported, 2)
        XCTAssertEqual(Set(first.cleanup.flatMap(\.old).map(\.id)), ["live", "edited"])
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        let confirmed = await clean(first.cleanup, confirmingEdits: true)
        XCTAssertEqual(confirmed.retired, 2)
        XCTAssertEqual(fake.items.count, 1)
    }

    func testRecoveryDoesNotLoseTheUpgradeWhenCreationReceiptArrivesAfterRestart() async throws {
        fake.add("plain.jpg", id: "old")
        let file = try disk.put("a/winner.jpg")
        try (Data(contentsOf: file) + Data([1])).write(to: file)
        fake.result = .unknown
        let first = await scan()
        XCTAssertTrue(first.cleanup.isEmpty)
        XCTAssertEqual(first.pending, .create)
        let created = try XCTUnwrap(fake.lastPlaceholder)
        fake.add("plain.jpg", id: created)
        fake.items[created]?.files[.original] = file
        fake.result = nil
        try await restart()
        let recovered = await scan()
        XCTAssertEqual(recovered.recovered, 1)
        XCTAssertEqual(recovered.cleanup.flatMap(\.old).map(\.id), ["old"])
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testRecoveredLongMoviePublishesItsOriginalNameImmediatelyAfterVerification() async throws {
        let sourceMovie = try disk.put("a/first.mov", "above.mov")
        fake.result = .unknown
        let lost = await scan()
        XCTAssertEqual(lost.pending, .create)
        let id = try XCTUnwrap(fake.lastPlaceholder)
        fake.result = nil
        fake.add("above.mov", id: id)
        fake.items[id]?.asset.duration = 50
        fake.items[id]?.files[.original] = sourceMovie
        let otherCopy = try disk.put("b/first.mov", "above.mov")
        try (Data(contentsOf: otherCopy) + Data([2])).write(to: otherCopy)
        try await restart()
        let recovered = await scan([source, other])
        XCTAssertEqual(recovered.recovered, 1)
        XCTAssertEqual(recovered.decisions["同名视频且无明确冲突"], 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }
}
