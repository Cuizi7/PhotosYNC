import XCTest
import Photos

final class LivePhotoTests: SyncTestCase {
    func testChangedSourceDuringExactLiveMatchIsNotReportedAsSkipped() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.jpg", id: "old")
        let still = try disk.put("a/input.jpg", "paired.jpg")
        try disk.put("a/input.mov", "paired.mov")
        fake.onPlayback = { [weak fake] in
            fake?.onPlayback = nil
            try Data(contentsOf: Fixtures.original("plain.jpg")).write(to: still, options: .atomic)
        }

        let interrupted = await scan()
        XCTAssertEqual(interrupted.skipped, 0)
        XCTAssertEqual(interrupted.issues.map(\.stage), [.read])
        XCTAssertEqual(interrupted.issues.first?.path, source.root.appendingPathComponent("input.jpg").path)
        XCTAssertTrue(interrupted.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLiveMatchLosingSourceDefersCleanupUntilRecovery() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.jpg", id: "old")
        try disk.put("a/input.jpg", "paired.jpg")
        try disk.put("a/input.mov", "paired.mov")
        let root = try XCTUnwrap(source).root
        let offline = disk.root.appendingPathComponent("gone")
        fake.onPlayback = { [weak fake] in
            fake?.onPlayback = nil
            try FileManager.default.moveItem(at: root, to: offline)
        }

        let interrupted = await scan()
        XCTAssertEqual(interrupted.phase, .offline)
        XCTAssertTrue(interrupted.issues.isEmpty)
        XCTAssertEqual(interrupted.skipped, 0)
        XCTAssertTrue(interrupted.cleanup.isEmpty)

        try FileManager.default.moveItem(at: offline, to: root)
        let recovered = await scan()
        XCTAssertEqual(recovered.decisions["原件内容相同"], 2)
        XCTAssertEqual(recovered.cleanup.flatMap(\.old).map(\.id), ["old"])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSplitLiveMatchRechecksTheSourceOfEachHalfBeforeSkippingEither() async throws {
        _ = try editedLive()
        let pair = try disk.secondPair(in: "a")
        let movie = other.root.appendingPathComponent("moved.mov")
        try FileManager.default.moveItem(at: pair.movie, to: movie)
        fake.onPlayback = { [weak fake] in
            fake?.onPlayback = nil
            try Data(contentsOf: Fixtures.original("above.mov")).write(to: movie, options: .atomic)
        }
        let result = await scan([source, other])
        XCTAssertEqual(result.sources.map(\.skipped), [0, 0])
        XCTAssertEqual(result.issues.map(\.stage), [.read])
        XCTAssertEqual(result.issues.first?.sourceID, other.id)
        XCTAssertEqual(result.issues.first?.path, movie.path)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testEditedPairRechecksExtraStillWithoutClaimingItAsAnEdit() async throws {
        let edit = try editedLive()
        let pair = try disk.secondPair(in: "a")
        let extra = source.root.appendingPathComponent("smaller.jpg")
        let bytes = try Data(contentsOf: pair.photo)
        try bytes.write(to: extra)
        for photo in [edit.photo, pair.photo] { try (bytes + Data([0])).write(to: photo) }
        fake.onPlayback = { [weak fake] in
            fake?.onPlayback = nil
            try Data(contentsOf: Fixtures.original("plain.jpg")).write(to: extra, options: .atomic)
        }

        let changed = await scan()
        XCTAssertEqual(changed.skipped, 0)
        XCTAssertEqual(changed.issues.map(\.path), [extra.path])
        XCTAssertTrue(changed.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)

        try bytes.write(to: extra)
        let stable = await scan()
        XCTAssertEqual(stable.decisions["与图库编辑版内容相同"], 2)
        XCTAssertEqual(stable.decisions["视觉匹配且尺寸覆盖"], 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUnreadableSplitEditDefersOnlyItsOwnCleanup() async throws {
        let edit = try editedLive()
        let native = try disk.secondPair(in: "native")
        try (Data(contentsOf: native.movie) + Data([0])).write(to: native.movie)
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.items["native"]?.files = [.original: native.photo, .motion: native.movie]
        fake.add("paired.jpg", id: "single")
        fake.items["single"]?.files[.original] = native.photo
        fake.denied["old"] = [.editMotion]
        try FileManager.default.copyItem(at: edit.photo, to: source.root.appendingPathComponent("still.jpg"))
        try FileManager.default.copyItem(at: edit.movie, to: other.root.appendingPathComponent("move.mov"))
        try disk.put("b/unrelated.mov", "above.mov")

        let failed = await scan([source, other])
        XCTAssertEqual(failed.issues.map(\.stage), [.library])
        XCTAssertTrue(failed.cleanup.isEmpty)
        XCTAssertEqual(fake.writes, [["unrelated.mov"]])

        fake.denied = [:]
        let recovered = await scan([source, other])
        XCTAssertEqual(recovered.decisions["与图库编辑版内容相同"], 2)
        XCTAssertEqual(recovered.cleanup.flatMap(\.old).map(\.id), ["single"])
        XCTAssertEqual(recovered.targets, 0)
    }

    func testRemovedLiveTargetIsNotRecreatedWhenScanningParentAfterRestart() async throws {
        let child = SourceFolder(try disk.directory("a/backup"))
        let identity = UUID().uuidString
        try disk.livePair(in: "a/backup", name: "pair", identifier: identity)
        fake.playback = false
        let original = await scan([child])
        XCTAssertEqual(original.targets, 1)
        XCTAssertEqual(original.phase, .partial)
        let target = try XCTUnwrap(fake.lastPlaceholder)
        let saved = try XCTUnwrap(fake.items.removeValue(forKey: target))
        fake.playback = true
        try await restart()

        let rescan = await scan()
        XCTAssertEqual(rescan.previous, 2)
        XCTAssertEqual(rescan.targets, 0)
        XCTAssertTrue(rescan.cleanup.isEmpty)
        XCTAssertTrue(rescan.issues.isEmpty)
        try await restart()
        XCTAssertEqual(try store.links().map(\.target), [target, target])
        let previousRoot = await scan([child])
        XCTAssertEqual(previousRoot.previous, 2)
        fake.items[target] = saved
        let restored = await scan()
        XCTAssertEqual(restored.previous, 2)
        XCTAssertTrue(restored.issues.isEmpty)
        XCTAssertTrue(restored.cleanup.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    private func editedLive(_ id: String = "old") throws -> (photo: URL, movie: URL) {
        let out = try disk.secondPair(in: "edits/\(id)")
        fake.add("paired.jpg", id: id, paired: "paired.mov")
        fake.items[id]?.asset.edited = true
        fake.items[id]?.files[.edit] = out.photo
        fake.items[id]?.files[.editMotion] = out.movie
        return out
    }

    func testMatchingEditDisappearsBeforePlaybackCompletes() async throws {
        _ = try editedLive()
        _ = try disk.secondPair(in: "a")
        fake.onPlayback = { [weak fake] in fake?.items["old"] = nil }
        let result = await scan()
        XCTAssertEqual(result.phase, .partial)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testEditedLiveWithNewPairIdentifier() async throws {
        _ = try editedLive()
        let files = try disk.secondPair(in: "a")
        for _ in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 2)
            XCTAssertEqual(result.targets, 0)
            XCTAssertEqual(result.previous, 0)
            XCTAssertEqual(result.cleanupCount, 0)
            XCTAssertTrue(result.issues.isEmpty)
            XCTAssertEqual(fake.physicalWrites, 0)
            XCTAssertNil(try store.receipt(SourceFile(folder: source, url: files.movie, kind: .video)))
            try await restart()
        }
    }

    func testEditedLiveWithOriginalIdentitySkipsOnlyCompleteEdits() async throws {
        let edit = try editedLive()
        fake.items["old"]?.files[.original] = edit.photo
        fake.items["old"]?.files[.motion] = edit.movie
        // Preserve the identifier but change bytes, as happens after an edit.
        let sourcePair = try disk.secondPair(in: "a")
        for url in [sourcePair.photo, sourcePair.movie] {
            try (Data(contentsOf: url) + Data([0])).write(to: url)
        }
        fake.items["old"]?.files[.edit] = sourcePair.photo
        fake.items["old"]?.files[.editMotion] = sourcePair.movie
        let result = await scan()
        XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 2)
        XCTAssertEqual(fake.physicalWrites, 0)
        XCTAssertEqual(result.cleanupCount, 0)
    }

    func testEditedLiveWithDifferentMotionStillImportsCompletePair() async throws {
        _ = try editedLive()
        let incoming = try disk.secondPair(in: "a")
        try (Data(contentsOf: incoming.movie) + Data([1])).write(to: incoming.movie)
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.imported, 2)
        XCTAssertNil(result.decisions["与图库编辑版内容相同"])
    }

    func testMissingEditedMotionDoesNotBorrowOriginalMotion() async throws {
        _ = try editedLive()
        fake.items["old"]?.files[.editMotion] = nil
        _ = try disk.secondPair(in: "a")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.imported, 2)
    }

    func testExactEditWithoutModelAndAmbiguousMovie() async throws {
        _ = try editedLive()
        let incoming = try disk.secondPair(in: "a")
        let missing = VisualEncoder(modelURL: disk.root.appendingPathComponent("absent.mlmodelc"))
        let result = await SyncRound(store: store, library: fake, encoder: missing).run(sources: [source])
        XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 2)
        try FileManager.default.copyItem(at: incoming.movie, to: source.root.appendingPathComponent("extra.mov"))
        let conflict = await scan()
        XCTAssertEqual(conflict.conflicts, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testEditedLiveRequiresOneCurrentPlayableTarget() async throws {
        _ = try editedLive()
        _ = try disk.secondPair(in: "a")
        fake.playback = false
        let held = await scan()
        XCTAssertEqual(held.targets, 0)
        XCTAssertFalse(held.issues.isEmpty)
        fake.playback = true
        fake.denied["old"] = [.editMotion]
        fake.items["old"]?.asset.revision = "2"
        let failed = await scan()
        XCTAssertEqual(failed.targets, 0)
        XCTAssertTrue(failed.issues.contains { $0.stage == .library })
        fake.denied.removeAll()
        fake.onRead = { [weak fake] id, part in
            if part == .editMotion { fake?.items[id]?.asset.revision = "3" }
        }
        let changed = await scan()
        XCTAssertTrue(changed.issues.isEmpty)
        XCTAssertEqual(changed.skipped, 0)
        fake.onRead = nil
        let next = await scan()
        XCTAssertEqual(next.decisions["与图库编辑版内容相同"], 2)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testDifferentEditedAssetsCannotJointlyCoverPair() async throws {
        _ = try editedLive("a")
        _ = try editedLive("b")
        fake.items["a"]?.files[.editMotion] = Fixtures.original("paired.mov")
        fake.items["b"]?.files[.edit] = Fixtures.original("paired.jpg")
        _ = try disk.secondPair(in: "a")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.imported, 2)
        XCTAssertNil(result.decisions["与图库编辑版内容相同"])
    }

    func testDeferredEditedPairAndUnrelatedSources() async throws {
        _ = try editedLive()
        let input = try disk.secondPair(in: "a")
        try FileManager.default.moveItem(at: input.movie, to: other.root.appendingPathComponent("other.mov"))
        try disk.put("b/unrelated.mov", "above.mov")
        let result = await scan([source, other])
        XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 2)
        XCTAssertEqual(result.processed, 3)
        XCTAssertEqual(result.sources.map(\.skipped), [1, 1])
        XCTAssertEqual(fake.writes, [["unrelated.mov"]])
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testLooseEditMismatchPublishesFirstSingleBeforeRoutingTheOtherHalf() async throws {
        let edit = try editedLive()
        let small = try smallerJPEG("paired.jpg")
        fake.items["old"]?.files[.original] = small
        var data = try Data(contentsOf: small)
        let token = try XCTUnwrap(data.range(of: Data("11111111-2222-3333-4444-555555555555".utf8)))
        data.replaceSubrange(token, with: "22222222-2222-3333-4444-555555555555".utf8)
        try data.write(to: edit.photo)
        fake.items["old"]?.files[.editMotion] = Fixtures.original("paired.mov")
        fake.reportsSizes = false
        let incoming = try disk.secondPair(in: "a/first")
        try FileManager.default.moveItem(at: incoming.movie, to: source.root.appendingPathComponent("other.mov"))
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.targets, 2)
        XCTAssertEqual(fake.writes.filter { $0.count == 1 }.count, 1)
        XCTAssertEqual(fake.writes.filter { $0.count == 2 }.count, 1)
    }

    func testAmbiguousEditedMotionDoesNotHoldUnrelatedLive() async throws {
        _ = try editedLive()
        fake.items["old"]?.asset.ambiguousEdit = .editMotion
        fake.reportsSizes = false
        _ = try disk.livePair(in: "a/unrelated", name: "other", identifier: "33333333-2222-3333-4444-555555555555")
        _ = try disk.secondPair(in: "a/matching")
        let result = await scan()
        XCTAssertEqual(fake.writes, [["other.jpg", "other.mov"]])
        XCTAssertEqual(result.issues.map(\.stage), [.library])
    }

    func testUnmatchedLooseMovieStillRequiresItsOwnEvidence() async throws {
        _ = try editedLive()
        fake.items["old"]?.files[.editMotion] = Fixtures.original("paired.mov")
        let native = try disk.secondPair(in: "native")
        try (Data(contentsOf: native.movie) + Data([0])).write(to: native.movie)
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        fake.items["existing"]?.files[.original] = native.photo
        fake.items["existing"]?.files[.motion] = native.movie
        let incoming = try disk.secondPair(in: "a")
        try FileManager.default.moveItem(at: incoming.movie, to: other.root.appendingPathComponent("loose.mov"))
        let result = await scan([source, other])
        XCTAssertEqual(result.sources.map(\.skipped), [1, 0])
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSingleEditedHalfCannotClaimWholeLive() async throws {
        let edit = try editedLive()
        try FileManager.default.copyItem(at: edit.movie, to: source.root.appendingPathComponent("alone.mov"))
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.processed, 1)
        XCTAssertNil(result.decisions["与图库编辑版内容相同"])
    }

    func testEditedPairAlreadyInLibraryAsSinglesIsNotCreatedAgain() async throws {
        let edit = try editedLive()
        fake.add("paired.jpg", id: "still")
        fake.items["still"]?.files[.original] = edit.photo
        fake.add("paired.mov", id: "motion")
        fake.items["motion"]?.files[.original] = edit.movie
        let result = await scan([])
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.cleanupCount, 0)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testEditedPairCompletedFromOneLibraryOriginalIsNotCreatedAgain() async throws {
        let edit = try editedLive()
        fake.add("paired.jpg", id: "still")
        fake.items["still"]?.files[.original] = edit.photo
        try FileManager.default.copyItem(at: edit.movie, to: source.root.appendingPathComponent("only.mov"))
        let result = await scan()
        XCTAssertEqual(result.decisions["与图库编辑版内容相同"], 1)
        XCTAssertEqual(result.cleanupCount, 0)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testBlockedSourcePairAndLibraryReadFailureHaveDistinctDiagnostics() async throws {
        fake.add("paired.jpg", id: "unreadable", paired: "paired.mov")
        fake.denied["unreadable"] = [.original]
        try disk.put("a/one.jpg", "paired.jpg")
        try disk.put("a/one.mov", "paired.mov")
        let result = await scan([source, other])
        XCTAssertTrue(result.issues.contains { $0.stage == .library })
        XCTAssertTrue(result.issues.contains { $0.stage == .verify && $0.code == .unverified })
        try assertSourceReasons(result, [["unverified": 1], [:]])
    }

    private func assertSourceReasons(_ result: RoundResult, _ expected: [[String: Int]]) throws {
        try SyncLog(folder: disk.root).append(result, round: "review", elapsed: 1)
        let data = try Data(contentsOf: disk.root.appendingPathComponent("sync.jsonl"))
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sources = try XCTUnwrap(entry["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.compactMap { $0["reasons"] as? [String: Int] }, expected)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(disk.root.path))
    }

    func testRejectedStandaloneMovieCanStillJoinALivePhoto() async throws {
        try disk.put("a/motion.mov", "paired.mov")
        fake.result = PhotoKitLibrary.failure(PHPhotosError(.invalidResource))
        let rejected = await scan()
        XCTAssertEqual(rejected.issues.map(\.diagnosticKey), ["videoRejected/3302"])
        try disk.put("a/still.jpg", "paired.jpg")
        let rejectedPair = await scan()
        XCTAssertEqual(rejectedPair.targets, 0)
        XCTAssertEqual(fake.physicalWrites, 2)
        fake.result = nil
        let paired = await scan()
        XCTAssertEqual(paired.targets, 1)
        XCTAssertEqual(paired.imported, 2)
        XCTAssertTrue(paired.issues.isEmpty)
        XCTAssertEqual(fake.writes.last, ["still.jpg", "motion.mov"])
    }

    func testVisualCopiesAreSkippedOnlyAfterSuccessfulPairCreation() async throws {
        try disk.put("a/a.jpg", "paired.jpg")
        let copy = try disk.put("a/z.jpg", "paired.jpg")
        try (Data(contentsOf: copy) + Data([0])).write(to: copy)
        try disk.put("a/body.mov", "paired.mov")
        fake.result = .rejected("cancelled")
        let rejected = await scan()
        XCTAssertEqual(rejected.imported, 0)
        XCTAssertEqual(rejected.skipped, 0)
        XCTAssertEqual(fake.physicalWrites, 1)

        fake.result = nil
        let saved = await scan()
        XCTAssertEqual(saved.imported, 2)
        XCTAssertEqual(saved.targets, 1)
        XCTAssertEqual(saved.skipped, 1)
        XCTAssertEqual(fake.writes.last, ["z.jpg", "body.mov"])
        try await restart()
        fake.reads = []
        let resumed = await scan()
        XCTAssertEqual(resumed.skipped, 1)
        XCTAssertEqual(resumed.sources.first?.previous, 2)
        XCTAssertTrue(fake.reads.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSavedLivePhotoIsVerifiedInTheSameRoundAfterPhotosChangesItsRevision() async throws {
        try disk.put("a/photo.jpg", "paired.jpg")
        try disk.put("a/motion.mov", "paired.mov")
        let result = await scan { [fake] progress in
            if progress.stage == .completion, let id = fake.lastPlaceholder {
                fake.items[id]?.asset.revision = "updated-by-photos"
            }
        }
        let id = try XCTUnwrap(fake.lastPlaceholder)
        XCTAssertEqual(fake.items[id]?.asset.revision, "updated-by-photos")
        XCTAssertEqual(result.phase, .complete)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertEqual(result.targets, 1)
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.phase, .complete)
        XCTAssertEqual(next.imported, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testChangedTargetMustStillHaveBothOriginalsOfTheRightPair() async throws {
        let different = try disk.secondPair(in: "other-pair")
        try disk.put("a/photo.jpg", "paired.jpg")
        let movie = try disk.put("a/motion.mov", "paired.mov")
        let result = await scan { [fake] progress in
            if progress.stage == .completion, let id = fake.lastPlaceholder {
                fake.items[id]?.asset.revision = "another-motion"
                fake.items[id]?.files[.motion] = different.movie
            }
        }
        XCTAssertEqual(result.phase, .partial)
        XCTAssertTrue(result.issues.contains { $0.stage == .verify })
        XCTAssertTrue(result.cleanup.isEmpty)
        let id = try XCTUnwrap(fake.lastPlaceholder)
        fake.items[id]?.asset.revision = "recovered"
        fake.items[id]?.files[.motion] = movie
        let next = await scan()
        XCTAssertEqual(next.phase, .complete)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testLiveAssembledFromUpdatedSinglesIndexesTheActualOriginals() async throws {
        fake.add("plain.jpg", id: "anchor")
        fake.add("paired.jpg", id: "still")
        fake.add("paired.mov", id: "motion")
        let still = try disk.put("library/new.jpg", "paired.jpg")
        let motion = try disk.put("library/new.mov", "paired.mov")
        for file in [still, motion] { try (Data(contentsOf: file) + Data([1])).write(to: file) }
        let first = await scan { [fake] state in
            guard state.stage == .completion else { return }
            for (id, file) in [("still", still), ("motion", motion)] {
                fake.items[id]?.files[.original] = file
                fake.items[id]?.asset.revision = "updated"
            }
        }
        XCTAssertEqual(first.targets, 1)
        fake.items["still"] = nil
        fake.items["motion"] = nil
        for file in [still, motion] {
            try FileManager.default.copyItem(at: file, to: source.root.appendingPathComponent(file.lastPathComponent))
        }
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.decisions["原件内容相同"], 2)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testLiveReviewLosingOneNativeUsesOnlyTheRemainingMovieEvidence() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        fake.add("paired.mov", id: "single")
        let result = await scan(budget: 1) { [fake] state in
            if state.stage == .completion { fake.items["second"] = nil }
        }
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["single"])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testNewlyUndatedLiveChangingDuringReviewCannotAuthorizeCleanup() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        let different = try disk.secondPair(in: "different")
        let result = await scan { [fake] state in
            guard state.stage == .completion else { return }
            fake.items["first"]?.asset.revision = nil
            fake.onRead = { [weak fake] id, part in
                if id == "first", part == .motion {
                    fake?.items[id]?.files[.original] = different.photo
                }
            }
        }
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testExistingLiveAndSurvivingSingleUseCurrentRevisionsForReview() async throws {
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        for id in ["missing", "remaining"] { fake.add("paired.jpg", id: id) }
        let result = await scan { [fake] state in
            if state.stage == .completion {
                fake.items["keeper"]?.asset.revision = "new-live"
                fake.items["remaining"]?.asset.revision = "new-still"
                fake.items["missing"] = nil
            }
        }
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.cleanup.first?.target.revision, "new-live")
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["remaining"])
        XCTAssertEqual(result.cleanup.first?.old.first?.revision, "new-still")
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testDisappearingLiveKeeperLeavesSinglesAloneWithoutAnIssue() async throws {
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        fake.add("paired.jpg", id: "still")
        fake.add("paired.mov", id: "movie")
        let first = await scan()
        XCTAssertEqual(first.cleanupCount, 2)
        let result = await scan { [fake] state in
            if state.stage == .completion { fake.items["keeper"] = nil }
        }
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRemovalDuringSourceLiveComparisonDoesNotReimportOrClaimSkip() async throws {
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        try disk.put("a/test.jpg", "paired.jpg")
        try disk.put("a/test.mov", "paired.mov")
        fake.onPlayback = { [weak fake] in fake?.items["keeper"] = nil }
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testNewReviewUsesCurrentVersionButStaleCleanupStillFails() async throws {
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        fake.add("paired.mov", id: "single")
        let before = await scan()
        XCTAssertEqual(before.cleanupCount, 1)
        let after = await scan { [fake] progress in
            if progress.stage == .completion { fake.items["keeper"]?.asset.revision = "updated" }
        }
        XCTAssertEqual(after.cleanup.first?.target.revision, "updated")
        XCTAssertEqual(after.cleanup.flatMap(\.old).map(\.id), ["single"])
        let stale = await clean(before.cleanup)
        XCTAssertEqual(stale.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
        let current = await clean(after.cleanup)
        XCTAssertEqual(current.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["single"])
    }

    func testLaterHalfAfterRestartSurvivesPlaybackFailure() async throws {
        try disk.put("a/photo.heic", "paired.heic")
        let single = await scan()
        XCTAssertEqual(single.imported, 1)
        XCTAssertTrue(single.issues.isEmpty)
        try await restart()
        try disk.put("b/motion.mov", "paired.mov")
        fake.playback = false
        let waiting = await scan([source, other])
        XCTAssertEqual(waiting.phase, .partial)
        XCTAssertTrue(waiting.cleanup.isEmpty)
        XCTAssertEqual(fake.items.values.filter(\.asset.live).count, 1)
        fake.playback = true
        let ready = await scan([source, other])
        XCTAssertEqual(ready.cleanupCount, 1)
        XCTAssertEqual(fake.physicalWrites, 2)
        let removed = await clean(ready.cleanup)
        XCTAssertEqual(removed.retired, 1)
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertTrue(try XCTUnwrap(fake.items.values.first).asset.live)
    }

    func testSourcePrioritySelectsEquivalentStillsAcrossFolders() async throws {
        fake.add("paired.mov", id: "old")
        try disk.put("a/z.jpg", "paired.jpg")
        try disk.put("b/a.jpg", "paired.jpg")
        let report = await scan([source, other])
        XCTAssertEqual(fake.writes, [["z.jpg", "paired.mov"]])
        XCTAssertEqual(report.imported, 1)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.cleanupCount, 1)
    }

    func testAChainOfSimilarPhotosIsNotDirectCoverage() async throws {
        // A matches B and B matches C. Only C is large enough, and it cannot cover A.
        try await putSimilarityChain("paired.jpg")
        try disk.put("a/motion.mov", "paired.mov")
        let state = await scan()
        XCTAssertEqual(state.conflicts, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testMultipleMotionsHoldThatPairOnly() async throws {
        try disk.put("a/p.jpg", "paired.jpg")
        for name in ["one", "two"] { try disk.put("a/\(name).mov", "paired.mov") }
        try disk.put("a/other.mov", "above.mov")
        let state = await scan()
        XCTAssertEqual(state.conflicts, 1)
        XCTAssertEqual(state.phase, .partial)
        XCTAssertEqual(fake.writes, [["other.mov"]])
    }

    func testCompletePairMayHaveDifferentMotionButALoneMotionMustMatch() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 2)
        try disk.put("b/later.jpg", "paired.jpg")
        fake.reads = []
        let reused = await scan([source, other])
        XCTAssertEqual(reused.skipped, 3)
        XCTAssertEqual(reused.decisions["原件内容相同"], 3)
        XCTAssertTrue(fake.reads.isEmpty)

        let changed = try disk.put("rev.mov", "paired.mov")
        try (Data(contentsOf: changed) + Data([0])).write(to: changed)
        fake.items["native"]?.files[.motion] = changed
        fake.items["native"]?.asset.revision = "new"
        try await restart()
        let complete = await scan()
        XCTAssertEqual(complete.skipped, 2)
        XCTAssertEqual(complete.conflicts, 0)
        try disk.put("b/alone/lone.mov", "paired.mov")
        let conflict = await scan([other])
        XCTAssertGreaterThan(conflict.conflicts, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testDisconnectDuringLiveComparisonRecoversWithoutReimport() async throws {
        for index in 1...22 {
            try disk.livePair(in: "a", name: "pair-\(index)", identifier: UUID().uuidString)
        }
        let files = FileManager.default
        let offline = disk.root.appendingPathComponent("unmounted")
        let originals = disk.root.appendingPathComponent("independent-originals")
        try files.copyItem(at: source.root, to: originals)
        // Photos owns a separate copy even if the source disappears.
        fake.beforeCallback = { [weak fake] in
            guard let id = fake?.lastPlaceholder, let item = fake?.items[id] else { return }
            fake?.items[id]?.files = item.files.mapValues { originals.appendingPathComponent($0.lastPathComponent) }
        }
        let reads = SourceReads()
        var savedBeforeLoss = 0
        let lost = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
            .run(sources: [source]) { state in
                if state.targets >= 8 && savedBeforeLoss == 0 {
                    savedBeforeLoss = state.targets
                    moveSource(self.source.root, to: offline)
                }
            }
        XCTAssertGreaterThanOrEqual(savedBeforeLoss, 8)
        XCTAssertLessThan(savedBeforeLoss, 22)
        XCTAssertEqual(lost.targets, savedBeforeLoss)
        XCTAssertEqual(lost.phase, .offline)
        XCTAssertEqual(ProgressSnapshot(lost).recoveryRoots, [source.id])
        XCTAssertTrue(lost.issues.isEmpty)
        XCTAssertTrue(lost.cleanup.isEmpty)
        try files.moveItem(at: offline, to: source.root)
        let recovered = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        XCTAssertEqual(recovered.phase, .complete)
        XCTAssertEqual(recovered.targets, 22 - savedBeforeLoss)
        let again = await scan()
        XCTAssertEqual(again.targets, 0)
        XCTAssertEqual(fake.physicalWrites, 22)
        XCTAssertEqual(fake.items.values.filter { $0.asset.live }.count, 22)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testQuickRemountRetriesOnlyInterruptedFiles() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        try disk.put("a/broken.jpg", "corrupt.heic")
        try disk.put("a/input.mov", "paired.mov")
        try disk.put("b/input.mov", "above.mov")
        let offline = disk.root.appendingPathComponent("gone")
        let root = try XCTUnwrap(source).root
        var now = ContinuousClock.now
        let reads = SourceReads(retryNow: { now })
        fake.onRead = { _, part in
            if part == .motion { moveSource(root, to: offline) }
        }
        let interrupted = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
            .run(sources: [source, other])
        XCTAssertEqual(interrupted.sources.map(\.state), [.offline, .finished])
        XCTAssertEqual(interrupted.issues.map(\.code), [.invalidMedia])
        XCTAssertEqual(interrupted.imported, 1)
        fake.onRead = nil
        try FileManager.default.moveItem(at: offline, to: root)
        now += .seconds(300)
        let resumed = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads)
            .run(sources: [source, other])
        XCTAssertEqual(resumed.issues.map(\.code), [.fileBackoff])
        XCTAssertEqual(resumed.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testLostKnownSourceCannotEnableLibraryCleanupInTheInterruptedRound() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        try disk.put("a/input.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        fake.add("paired.jpg", id: "old")
        let offline = disk.root.appendingPathComponent("gone")
        for withUnrelatedFile in [false, true] {
            if withUnrelatedFile {
                try FileManager.default.moveItem(at: offline, to: source.root)
                try disk.put("a/plain.jpg")
            }
            let lost = await SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
                let page = try await folder.list(url)
                try FileManager.default.moveItem(at: folder.root, to: offline)
                return page
            }).run(sources: [source])
            XCTAssertEqual(lost.phase, .offline)
            XCTAssertTrue(lost.cleanup.isEmpty)
        }
        let independent = await scan()
        XCTAssertEqual(independent.cleanupCount, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testDisconnectBeforeSavingOneHalfHoldsItsPartnerInAnotherSource() async throws {
        try disk.put("a/still.jpg", "paired.jpg")
        try disk.put("b/motion.mov", "paired.mov")
        try disk.put("b/unrelated.mov", "above.mov")
        let root = try XCTUnwrap(source).root
        let offline = disk.root.appendingPathComponent("gone")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.beforeWrite = { [weak fake] in
            fake?.beforeWrite = nil
            moveSource(root, to: offline)
            gate.continuation.finish()
        }
        let second = other.id
        let interrupted = await SyncRound(store: store, library: fake, encoder: encoder, listing: { folder, url in
            if folder.id == second { for await _ in gate.stream {} }
            return try await folder.list(url)
        }).run(sources: [source, other])
        XCTAssertEqual(interrupted.sources.map(\.state), [.offline, .finished])
        XCTAssertTrue(interrupted.issues.isEmpty)
        XCTAssertEqual(fake.writes, [["unrelated.mov"]])
        XCTAssertTrue(interrupted.cleanup.isEmpty)
    }

    func testDisconnectDuringDeferredPairReviewHoldsTheWholeGroup() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        try disk.put("a/input.mov", "paired.mov")
        let offline = disk.root.appendingPathComponent("gone")
        let root = try XCTUnwrap(source).root
        fake.onRead = { [weak fake] _, part in
            guard part == .motion else { return }
            fake?.onRead = nil
            moveSource(root, to: offline)
        }
        let interrupted = await scan()
        XCTAssertEqual(interrupted.phase, .offline)
        XCTAssertTrue(interrupted.issues.isEmpty)
        XCTAssertTrue(interrupted.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
        let libraryOnly = await scan()
        XCTAssertEqual(libraryOnly.cleanupCount, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRepeatedOriginalReadFailureBacksOffAcrossSuccessfulMetadataChecks() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        let sourceURL = try disk.put("a/motion.mov", "paired.mov")
        let offline = disk.root.appendingPathComponent("offline.mov")
        let files = FileManager.default
        let start = ContinuousClock.now
        var now = start
        let reads = SourceReads(retryNow: { now })
        func run(_ minutes: Int) async -> RoundResult {
            now = start + .seconds(minutes * 60)
            return await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }

        // Disconnect the original just as its counterpart becomes available.
        fake.onRead = { _, part in
            if part == .motion {
                do { try files.moveItem(at: sourceURL, to: offline) }
                catch { XCTFail("Could not simulate disconnection: \(error)") }
            }
        }
        for minutes in [0, 30] {
            let failure = await run(minutes)
            XCTAssertEqual(failure.phase, .partial)
            XCTAssertTrue(files.fileExists(atPath: offline.path))
            try files.moveItem(at: offline, to: sourceURL)
        }
        fake.onRead = nil
        fake.reads.removeAll()
        let early = await run(60)
        XCTAssertEqual(early.issues.map(\.code), [.fileBackoff])
        XCTAssertTrue(fake.reads.isEmpty)
        let ready = await run(90)
        XCTAssertEqual(ready.skipped, 1)
        XCTAssertEqual(ready.phase, .complete)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOneChangingTargetDoesNotBlockOrdinaryImports() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        try disk.put("a/motion.mov", "paired.mov")
        try disk.put("a/other.mov", "above.mov")
        fake.onRead = { [weak fake] _, part in
            if part == .motion { fake?.items["native"]?.asset.revision = "2" }
        }
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(result.cleanup.isEmpty)
        fake.onRead = nil
        let next = await scan()
        XCTAssertTrue(next.issues.isEmpty)
        XCTAssertEqual(next.skipped, 1)
        XCTAssertEqual(next.previous, 1)
        XCTAssertEqual(fake.writes, [["other.mov"]])
    }

    func testUnknownNativeBlocksCleanupUntilBothCanBeVerified() async throws {
        fake.add("paired.jpg", id: "unreadable", paired: "paired.mov")
        fake.denied["unreadable"] = [.original]
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let unknown = await scan()
        XCTAssertFalse(unknown.issues.isEmpty)
        fake.add("paired.jpg", id: "known", paired: "paired.mov")
        fake.add("paired.mov", id: "single")
        let unsafe = await scan()
        XCTAssertTrue(unsafe.cleanup.isEmpty)
        XCTAssertFalse(unsafe.issues.isEmpty)
        fake.denied.removeAll()
        let ready = await scan()
        XCTAssertEqual(ready.skipped, 2)
        XCTAssertEqual(ready.cleanupCount, 2)
        XCTAssertEqual(ready.cleanup.first?.target.id, "known")
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testBetterSourceMustBeSavedAndPlayableBeforeListingThreeLiveCopies() async throws {
        for id in ["first", "second", "third"] {
            fake.add("paired.jpg", id: id, paired: "paired.mov")
        }
        fake.items["second"]?.asset.revision = nil
        fake.items["third"]?.asset.revision = nil
        try disk.put("a/full.jpg", "paired.jpg")
        let video = try disk.put("a/full.mov", "paired.mov")
        try (Data(contentsOf: video) + Data([0, 1])).write(to: video)
        fake.result = .rejected("cancelled")
        let failed = await scan()
        XCTAssertEqual(failed.imported, 0)
        XCTAssertTrue(failed.cleanup.isEmpty)
        fake.result = nil
        fake.beforeCallback = { [weak fake] in fake?.playback = false }
        let waiting = await scan()
        XCTAssertEqual(waiting.imported, 2)
        XCTAssertTrue(waiting.cleanup.isEmpty)
        fake.playback = true
        fake.beforeCallback = nil
        try await restart()
        let ready = await scan()
        XCTAssertEqual(ready.cleanup.first?.target.id, fake.lastPlaceholder)
        XCTAssertEqual(Set(ready.cleanup.flatMap(\.old).map(\.id)), ["first", "second", "third"])
        XCTAssertEqual(fake.physicalWrites, 2)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        let result = await clean(ready.cleanup)
        XCTAssertEqual(result.retired, 3)
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
        let resumed = await scan()
        XCTAssertEqual(resumed.imported, 0)
        XCTAssertEqual(resumed.cleanupCount, 0)
        XCTAssertEqual(fake.physicalWrites, 3)
    }

    func testCompletePairCanReplaceSeveralReencodedStillsAfterItPlays() async throws {
        for id in ["a", "b", "c"] { fake.add("paired.heic", id: id) }
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let ready = await scan()
        XCTAssertEqual(fake.writes, [["p.jpg", "p.mov"]])
        XCTAssertEqual(ready.cleanupCount, 3)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        let result = await clean(ready.cleanup)
        XCTAssertEqual(result.retired, 3)
        XCTAssertEqual(fake.items.count, 1)
    }

    func testQualityUpgradeReviewsTheCurrentVersionOfThePreviousTarget() async throws {
        fake.add("paired.jpg", id: "old", paired: "paired.mov")
        fake.add("paired.mov", id: "single")
        let before = await scan()
        XCTAssertEqual(before.cleanupCount, 1)
        try disk.put("a/p.jpg", "paired.jpg")
        let video = try disk.put("a/p.mov", "paired.mov")
        try (Data(contentsOf: video) + Data([0])).write(to: video)
        let after = await scan { [fake] progress in
            if progress.stage == .completion { fake.items["old"]?.asset.revision = "updated" }
        }
        XCTAssertEqual(after.imported, 2)
        XCTAssertEqual(after.phase, .complete)
        XCTAssertEqual(after.cleanup.flatMap(\.old).map(\.id), ["old"])
        XCTAssertEqual(after.cleanup.first?.old.first?.revision, "updated")
        XCTAssertTrue(fake.deletedIDs.isEmpty)
        let repeated = await scan()
        XCTAssertTrue(repeated.cleanup == after.cleanup, "An unchanged review must remain valid")
    }

    func testUpgradeCanVerifyANewTargetUpdatedWhileReadingOtherOriginals() async throws {
        fake.add("paired.jpg", id: "a", paired: "paired.mov")
        try disk.put("a/p.jpg", "paired.jpg")
        let video = try disk.put("a/p.mov", "paired.mov")
        try (Data(contentsOf: video) + Data([0])).write(to: video)
        fake.onRead = { [weak fake] id, _ in
            if id == "a", let created = fake?.lastPlaceholder {
                fake?.items[created]?.asset.revision = "updated"
            }
        }
        let result = await scan()
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.cleanup.first?.target.revision, "updated")
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["a"])
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testProtectedFormerKeeperDoesNotBlockReviewOfOtherLivePhotos() async throws {
        for id in ["a", "b", "c"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        let first = await scan()
        XCTAssertEqual(first.cleanupCount, 2)
        let keeper = try XCTUnwrap(first.cleanup.first?.target.id)
        fake.items[keeper]?.asset.protected = true
        let next = await scan()
        XCTAssertEqual(next.cleanupCount, 1)
        XCTAssertNotEqual(next.cleanup.first?.target.id, keeper)
        let stale = await clean(first.cleanup)
        XCTAssertEqual(stale.retired, 0)
        let confirmed = await clean(next.cleanup)
        XCTAssertEqual(confirmed.retired, 1)
        XCTAssertNotNil(fake.items[keeper])
    }

    func testCurrentPhotosEditOutranksALargerFileWithTheSameDimensions() async throws {
        fake.add("paired.jpg", id: "keeper", paired: "paired.mov")
        fake.add("paired.mov", id: "single")
        let before = await scan()
        XCTAssertEqual(before.cleanupCount, 1)
        fake.add("paired.jpg", id: "bigger", paired: "paired.mov")
        let video = try disk.put("library/longer.mov", "paired.mov")
        try (Data(contentsOf: video) + Data([0])).write(to: video)
        fake.items["bigger"]?.files[.motion] = video
        let after = await scan { [fake] progress in
            if progress.stage == .completion {
                fake.items["keeper"]?.asset.revision = "edited"
                fake.items["keeper"]?.asset.edited = true
            }
        }
        XCTAssertEqual(after.cleanup.first?.target.id, "keeper")
        XCTAssertEqual(Set(after.cleanup.flatMap(\.old).map(\.id)), ["bigger", "single"])
    }

    func testChangedIncumbentStopsQualityUpgradeBeforeWriting() async throws {
        fake.add("paired.jpg", id: "old", paired: "paired.mov")
        try disk.put("a/p.jpg", "paired.jpg")
        let video = try disk.put("a/p.mov", "paired.mov")
        try (Data(contentsOf: video) + Data([0])).write(to: video)
        fake.beforeWrite = { [weak fake] in fake?.items["old"]?.asset.revision = "2" }
        let result = await scan()
        XCTAssertEqual(result.imported, 0)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(result.cleanup.isEmpty)
    }

    func testUnreadableLibraryMotionDuringExactMatchIsNotASourceWriteFailure() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.denied["native"] = [.motion]
        try disk.put("a/input.jpg", "paired.jpg")
        try disk.put("a/input.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.phase, .partial)
        XCTAssertTrue(fake.writes.isEmpty)
        try assertSourceReasons(result, [[:]])
    }

    func testLibraryLimitVerifyingAVisualCopyDoesNotBelongToTheSourceStill() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.motionFailure = MediaError.originalTooLarge
        let copy = try disk.put("a/copy.jpg", "paired.jpg")
        try (Data(contentsOf: copy) + Data([0])).write(to: copy)
        let result = await scan()
        XCTAssertEqual(result.limited, 1)
        try assertSourceReasons(result, [[:]])
    }

    func testAmbiguousLibraryStillsAreNotAProblemWithTheSourceMovie() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id) }
        try disk.put("a/input.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertTrue(fake.writes.isEmpty)
        try assertSourceReasons(result, [[:]])
    }

    func testOutageDoesNotHideMovieFailuresAlreadyFoundBeforeCheckingPhotos() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 45
        fake.reportsSizes = false
        try disk.put("a/first.mov", "corrupt.mov")
        try disk.put("a/second.mov", "corrupt.mov")
        let root = try XCTUnwrap(source).root
        let offline = disk.root.appendingPathComponent("gone")
        fake.digestOnly = { _, _ in
            moveSource(root, to: offline)
            return try Resource(Fixtures.original("above.mov")).contentID()
        }
        let reads = SourceReads()
        let lost = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        XCTAssertEqual(lost.phase, .offline)
        let parserFailures = lost.issues.filter { $0.code == .videoRead || $0.code == .invalidMedia }
        XCTAssertFalse(parserFailures.isEmpty)
        fake.digestOnly = nil
        try FileManager.default.moveItem(at: offline, to: root)
        let resumed = await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        let delayed = resumed.issues.filter { $0.code == .fileBackoff }
        XCTAssertEqual(Set(parserFailures.map(\.path)), Set(delayed.map(\.path)))
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testMissingLibraryCopyDuringComparisonDoesNotDelayTheSourceMovie() async throws {
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        try disk.put("a/input.mov", "paired.mov")
        let reads = SourceReads()
        func run() async -> RoundResult {
            await SyncRound(store: store, library: fake, encoder: encoder, reads: reads).run(sources: [source])
        }
        fake.items["existing"]?.files[.motion] = disk.root.appendingPathComponent("missing-original.mov")
        let interrupted = await run()
        XCTAssertEqual(interrupted.phase, .partial)
        XCTAssertEqual(interrupted.sources.first?.state, .finished)
        XCTAssertFalse(interrupted.issues.isEmpty)
        XCTAssertTrue(interrupted.issues.allSatisfy { $0.sourceID == nil })
        fake.items["existing"]?.files[.motion] = Fixtures.original("paired.mov")
        let resumed = await run()
        XCTAssertTrue(resumed.issues.isEmpty)
        XCTAssertEqual(resumed.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLibraryMotionLimitIsNotAttributedToAnImmediateSourceMovie() async throws {
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        fake.motionFailure = MediaError.originalTooLarge
        try disk.put("a/input.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.limited, 1)
        XCTAssertTrue(result.cleanup.isEmpty)
        try assertSourceReasons(result, [[:]])
    }

    func testConflictingMoviesBelongToTheirOwnFolderDuringComparison() async throws {
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        for folder in ["a", "b"] {
            let still = try disk.put(folder + "/image.jpg", "paired.jpg")
            try (Data(contentsOf: still) + Data([0])).write(to: still)
            try disk.put(folder + "/first.mov", "paired.mov")
        }
        try disk.put("b/second.mov", "paired.mov")
        let result = await scan([source, other])
        XCTAssertEqual(result.conflicts, 1)
        try assertSourceReasons(result, [[:], ["pairConflict": 1]])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testLibraryMotionLimitIsNotAttributedToAWaitingSourceMovie() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        fake.motionFailure = MediaError.originalTooLarge
        try disk.put("a/input.mov", "paired.mov")
        let result = await scan()
        XCTAssertEqual(result.limited, 1)
        XCTAssertTrue(result.cleanup.isEmpty)
        try assertSourceReasons(result, [[:]])
    }

    func testConflictingLoneMovieDoesNotHideIndependentVerifiedCopies() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        let movie = try disk.put("a/other.mov", "paired.mov")
        try (Data(contentsOf: movie) + Data([0])).write(to: movie)
        let result = await scan()
        XCTAssertEqual(result.conflicts, 1)
        try assertSourceReasons(result, [["pairConflict": 1]])
        XCTAssertEqual(result.cleanupCount, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testExactStandaloneMotionDoesNotRequireVisualDecoding() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.mov", id: "exact")
        let result = await scan(budget: 1)
        XCTAssertEqual(result.limited, 1)
        XCTAssertEqual(result.cleanupCount, 1)
        let finished = await clean(result.cleanup)
        XCTAssertEqual(finished.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["exact"])
    }

    func testIsolatedMotionCannotBlockOrBorrowTheCompleteSourceComparison() async throws {
        for id in ["one", "two"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        try disk.put("a/large.jpg", "paired.jpg")
        let movie = try disk.put("a/large.mov", "paired.mov")
        try (Data(contentsOf: movie) + Data([0])).write(to: movie)
        try disk.put("b/not-identical.mov", "paired.mov")
        let result = await scan([source, other])
        XCTAssertEqual(fake.writes, [["large.jpg", "large.mov"]])
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertEqual(result.cleanupCount, 2)
    }

    func testProtectedStillDoesNotBlockExactMotionWhenVisualBudgetIsExhausted() async throws {
        fake.add("paired.jpg", id: "kept", paired: "paired.mov")
        fake.add("paired.mov", id: "motion")
        fake.add("paired.jpg", id: "protected")
        fake.items["protected"]?.asset.protected = true
        fake.add("paired.jpg", id: "shared")
        fake.sharedIDs.insert("shared")
        let preview = await scan(budget: 1)
        XCTAssertEqual(preview.cleanup.flatMap(\.old).map(\.id), ["motion"])
        let done = await clean(preview.cleanup)
        XCTAssertEqual(done.retired, 1)
        XCTAssertNotNil(fake.items["protected"])
        XCTAssertNotNil(fake.items["shared"])
    }

    func testCompletingAFormerMotionOnlyComparisonReusesTheVerifiedQuality() async throws {
        fake.add("paired.jpg", id: "kept", paired: "paired.mov")
        fake.add("paired.mov", id: "motion")
        _ = await scan()
        try disk.put("a/p.jpg", "paired.jpg")
        try disk.put("a/p.mov", "paired.mov")
        let ready = await scan()
        XCTAssertEqual(ready.skipped, 2)
        fake.reads = []
        let updated = await scan()
        XCTAssertEqual(updated.skipped, 2)
        XCTAssertEqual(updated.cleanupCount, 1)
        XCTAssertTrue(fake.reads.isEmpty)
    }

    func testMultipleTargetsReuseExactEvidenceOnlyForUnchangedLoneMotion() async throws {
        for id in ["first", "other"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        try disk.put("a/old.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        XCTAssertEqual(first.cleanupCount, 1)
        fake.reads = []
        try await restart()
        let resumed = await scan()
        XCTAssertEqual(resumed.skipped, 1)
        XCTAssertTrue(fake.reads.isEmpty)
        fake.items["first"]?.asset.revision = "updated"
        let revised = await scan()
        XCTAssertEqual(revised.skipped, 1)
        XCTAssertTrue(fake.reads.contains { $0.part == .motion && $0.id == "first" })
    }

    func testDifferentImagesWithOnePairingIDRemainInConflictOnWarmScan() async throws {
        for id in ["first", "other"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        let file = try disk.put("library/unrelated.jpg", "plain.jpg")
        // Copy just the EXIF segment with the pairing ID into an unrelated corpus image.
        let paired = try Data(contentsOf: Fixtures.original("paired.jpg"))
        var bytes = try Data(contentsOf: Fixtures.samples.appendingPathComponent("images/cc-01-1-half.jpg"))
        bytes.insert(contentsOf: paired[20..<168], at: 20)
        try bytes.write(to: file)
        fake.items["other"]?.files[.original] = file
        for pass in 0..<2 {
            let result = await scan()
            XCTAssertEqual(result.conflicts, 1)
            XCTAssertTrue(result.cleanup.isEmpty)
            if pass == 1 { XCTAssertTrue(fake.reads.isEmpty) }
            fake.reads = []
        }
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testCompleteSourcePairsCompeteWithoutMixingTheirPhotosAndMovies() async throws {
        fake.add("paired.jpg", id: "existing", paired: "paired.mov")
        let first = try disk.put("a/one.jpg", "paired.jpg")
        try (Data(contentsOf: first) + Data([0])).write(to: first)
        try disk.put("a/one.mov", "paired.mov")
        try disk.put("b/two.jpg", "paired.jpg")
        let motion = try disk.put("b/two.mov", "paired.mov")
        try (Data(contentsOf: motion) + Data([0, 1])).write(to: motion)
        let result = await scan([source, other])
        XCTAssertEqual(result.conflicts, 0)
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(fake.writes, [["two.jpg", "two.mov"]])
        XCTAssertEqual(result.cleanup.flatMap(\.old).map(\.id), ["existing"])
        let next = await scan([other, source])
        XCTAssertEqual(next.skipped, 2)
        XCTAssertEqual(next.imported, 0)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testPixelsOutrankBytesAndUnchangedDatedCopiesDoNotDownloadAgain() async throws {
        fake.add("paired.jpg", id: "small", paired: "paired.mov")
        fake.add("paired.jpg", id: "full", paired: "paired.mov")
        let url = try disk.put("library/smaller.jpg", "paired.jpg")
        var jpeg = try Data(contentsOf: url)
        // The frozen JPEG occupies one 16x16 block. Crop one row and column with its frame header.
        let size = try XCTUnwrap(jpeg.range(of: Data([0xff, 0xc0, 0, 17, 8, 0, 16, 0, 16])))
        jpeg[size.upperBound - 1] = 15
        jpeg[size.upperBound - 3] = 15
        try (jpeg + Data(count: 1_000)).write(to: url)
        fake.items["small"]?.files[.original] = url
        let first = await scan()
        XCTAssertEqual(first.cleanup.first?.target.id, "full")
        XCTAssertEqual(first.cleanup.flatMap(\.old).map(\.id), ["small"])
        try await restart()
        fake.reads = []
        let ready = await scan()
        XCTAssertTrue(fake.reads.isEmpty)
        XCTAssertEqual(ready.cleanup, first.cleanup)
        let result = await clean(ready.cleanup)
        XCTAssertEqual(result.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["small"])
    }

    func testLargestExistingLiveWinsOverStaticAndDifferentMovieCopies() async throws {
        fake.add("paired.jpg", id: "a", paired: "paired.mov")
        fake.add("paired.jpg", id: "z", paired: "paired.mov")
        let movie = try disk.put("library/longer.mov", "paired.mov")
        try (Data(contentsOf: movie) + Data([0])).write(to: movie)
        fake.items["z"]?.files[.motion] = movie
        fake.add("paired.mov", id: "different-movie")
        fake.add("paired.jpg", id: "standalone")
        let copy = try disk.put("library/other.jpg", "paired.jpg")
        try (Data(contentsOf: copy) + Data(count: 32_000)).write(to: copy)
        fake.items["standalone"]?.files[.original] = copy
        fake.add("paired.jpg", id: "shared", paired: "paired.mov")
        fake.sharedIDs.insert("shared")
        fake.add("paired.jpg", id: "protected", paired: "paired.mov")
        fake.items["protected"]?.asset.protected = true
        let ready = await scan()
        XCTAssertEqual(ready.cleanup.first?.target.id, "z")
        XCTAssertEqual(Set(ready.cleanup.flatMap(\.old).map(\.id)), ["a", "standalone"])
        XCTAssertTrue(fake.writes.isEmpty)
        let done = await clean(ready.cleanup)
        XCTAssertEqual(done.retired, 2)
        XCTAssertEqual(Set(fake.items.keys), ["z", "shared", "protected", "different-movie"])
    }

    func testNoBackgroundDeletionOrRepeatedDownloadWhileOtherWorkContinues() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        let first = await scan()
        XCTAssertEqual(first.cleanupCount, 1)
        XCTAssertEqual(fake.reads.filter { $0.id == "native" && $0.part == .motion }.count, 1)
        try await restart()
        fake.reads = []
        try disk.put("a/new.mov", "above.mov")
        let next = await scan()
        XCTAssertEqual(next.phase, .complete)
        XCTAssertEqual(next.imported, 1)
        XCTAssertEqual(next.cleanupCount, 1)
        XCTAssertEqual(fake.writes, [["new.mov"]])
        XCTAssertTrue(fake.reads.isEmpty)
    }

    func testReencodedStillsQualifyWhileProtectedAndDifferentExtraMotionsRemain() async throws {
        fake.add("paired.jpg", id: "native", paired: "paired.mov")
        fake.add("paired.mov", id: "eligible")
        fake.add("paired.heic", id: "different")
        fake.add("paired.mov", id: "protected")
        fake.items["protected"]?.asset.protected = true
        fake.add("paired.jpg", id: "edited")
        fake.items["edited"]?.asset.edited = true
        fake.add("paired.jpg", id: "shared")
        fake.sharedIDs.insert("shared")
        for (id, motion) in [("dual", "paired.mov"), ("extra", "above.mov")] {
            fake.add("paired.jpg", id: id)
            fake.items[id]?.asset.extraMotion = true
            fake.items[id]?.files[.motion] = Fixtures.original(motion)
        }
        let report = await scan()
        XCTAssertEqual(Set(report.cleanup.flatMap(\.old).map(\.id)), ["eligible", "dual", "different"])
        let result = await clean(report.cleanup)
        XCTAssertEqual(result.retired, 3)
        XCTAssertEqual(Set(fake.items.keys), ["native", "shared", "edited", "extra", "protected"])
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testCandidatesFollowSharingAndTargetVersionChanges() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        try disk.put("a/copy.jpg", "paired.jpg")
        for (shared, revision, count) in [(true, "1", 0), (false, "1", 1), (false, "2", 1), (true, "2", 0)] {
            fake.sharedIDs = shared ? ["old"] : []
            fake.items["target"]?.asset.revision = revision
            let result = await scan()
            XCTAssertEqual(result.cleanupCount, count, "shared=\(shared) target=\(revision)")
        }
        fake.sharedIDs.removeAll()
        fake.items["target"]?.asset.protected = true
        let protected = await scan()
        XCTAssertTrue(protected.cleanup.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testPartialCleanupKeepsProtectedSiblingUntilItBecomesEligible() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.jpg", id: "shared")
        fake.add("paired.mov", id: "old")
        fake.sharedIDs.insert("shared")
        let first = await scan()
        XCTAssertEqual(first.cleanup.flatMap(\.old).map(\.id), ["old"])
        let removed = await clean(first.cleanup)
        XCTAssertEqual(removed.retired, 1)
        try await restart()
        let held = await scan()
        XCTAssertTrue(held.cleanup.isEmpty)
        XCTAssertEqual(Set(fake.items.keys), ["shared", "target"])

        fake.sharedIDs.removeAll()
        let reviewed = await scan()
        XCTAssertEqual(reviewed.cleanup.flatMap(\.old).map(\.id), ["shared"])
        XCTAssertEqual(fake.deletedIDs, ["old"])
        let last = await clean(reviewed.cleanup)
        XCTAssertEqual(last.retired, 1)
        XCTAssertEqual(Set(fake.items.keys), ["target"])
    }

    func testVisualSourceSkipCannotAuthorizeAnUnreadableLibraryStill() async throws {
        fake.add("paired.jpg", id: "target", paired: "paired.mov")
        fake.add("paired.jpg", id: "alternate")
        let copy = try disk.put("a/copy.jpg", "paired.jpg")
        try (Data(contentsOf: copy) + Data([0])).write(to: copy)
        fake.items["alternate"]?.files[.original] = copy
        fake.denied["alternate"] = [.original]
        let unreadable = await scan()
        XCTAssertEqual(unreadable.skipped, 1)
        XCTAssertTrue(unreadable.cleanup.isEmpty)
        fake.denied.removeAll()
        try await restart()
        let verified = await scan()
        XCTAssertEqual(verified.cleanup.flatMap(\.old).map(\.id), ["alternate"])
        fake.denied["alternate"] = [.original]
        let refused = await clean(verified.cleanup)
        XCTAssertEqual(refused.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOversizeMotionWaitsForChangeButBusySpaceRetries() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.add("paired.jpg", id: "old")
        fake.motionFailure = MediaError.originalTooLarge
        for _ in 0..<2 {
            let limited = await scan()
            XCTAssertTrue(limited.cleanup.isEmpty)
            XCTAssertEqual(limited.limited, 1)
        }
        XCTAssertEqual(fake.reads.filter { $0.part == .motion }.count, 1)
        fake.items["live"]?.asset.revision = "2"
        fake.motionFailure = MediaError.spaceBusy
        let busy = await scan()
        XCTAssertEqual(busy.phase, .partial)
        fake.motionFailure = nil
        let recovered = await scan()
        XCTAssertEqual(recovered.cleanupCount, 1)
    }
}
