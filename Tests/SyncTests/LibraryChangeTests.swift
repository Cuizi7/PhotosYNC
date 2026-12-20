import XCTest

final class LibraryChangeTests: SyncTestCase {
    func testMissingSixAndRevisedOne() async throws {
        fake.reportsSizes = false
        for i in 0..<6 { fake.add(i == 5 ? "above.mov" : "plain.jpg", id: "gone\(i)") }
        fake.add("paired.jpg", id: "revised")
        fake.readFailure = StaleAsset()
        fake.onRead = { [weak fake] id, _ in
            if id.hasPrefix("gone") {
                fake?.items[id] = nil
                if id == "gone5" { fake?.readFailure = nil }
            } else if fake?.items[id]?.asset.revision == "1" {
                fake?.items[id]?.asset.revision = "2"
                fake?.items[id]?.files[.original] = Fixtures.original("plain.jpg")
            }
        }
        try disk.put("a/copy.jpg")
        try disk.put("a/unrelated.mov", "below.mov")
        let result = await scan()
        XCTAssertEqual(result.checked, 7)
        XCTAssertEqual(result.total, 7)
        XCTAssertEqual(result.retryCount, 0)
        XCTAssertTrue(result.issues.isEmpty, "\(result.issues)")
        XCTAssertEqual(result.phase, .complete)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.writes, [["unrelated.mov"]])
        XCTAssertEqual(try store.links().first { $0.path.hasSuffix("/copy.jpg") }?.target, "revised")
    }

    func testDisappearingRelationshipIsUnknownUntilNextCatalog() async throws {
        fake.add("above.mov", id: "anchor")
        fake.add("plain.jpg", id: "known")
        try disk.put("a/copy.jpg")
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        fake.items["known"]?.asset.revision = "2"
        let saved = fake.items["known"]
        fake.onRead = { [weak fake] id, _ in if id == "known" { fake?.items[id] = nil } }
        let changing = await scan()
        XCTAssertEqual(changing.relationships["known"]?.photos, .unknown)
        XCTAssertEqual(changing.phase, .partial)
        XCTAssertTrue(changing.issues.isEmpty)
        XCTAssertEqual(changing.skipped, 0)
        XCTAssertEqual(try store.links().map(\.target), ["known"])
        fake.onRead = nil
        try await restart()
        let gone = await scan()
        XCTAssertEqual(gone.relationships["known"]?.photos, .missing)
        XCTAssertEqual(gone.skipped, 1)
        fake.items["known"] = saved
        let back = await scan()
        XCTAssertEqual(back.relationships["known"]?.photos, .present)
        XCTAssertEqual(back.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testRealReadFailureStillReportedWhenAssetVanishes() async {
        fake.add("plain.jpg", id: "item")
        fake.readFailure = SyncProblem("timeout", code: .downloadTimeout)
        fake.onRead = { [weak fake] id, _ in fake?.items[id] = nil }
        let result = await scan()
        XCTAssertEqual(result.issues.map(\.code), [.downloadTimeout])
        XCTAssertEqual(result.retryCount, 1)
    }

    func testChangeAtEditRebuildsFromCurrentOriginal() async throws {
        fake.add("plain.jpg", id: "changing")
        fake.items["changing"]?.asset.edited = true
        fake.items["changing"]?.files[.edit] = Fixtures.original("plain.jpg")
        fake.onRead = { [weak fake] id, part in
            guard part == .edit else { return }
            fake?.items[id]?.asset.revision = "2"
            fake?.items[id]?.asset.edited = false
            fake?.items[id]?.files = [.original: Fixtures.samples.appendingPathComponent("images/cc-01-1-metadata.jpg")]
        }
        try disk.put("a/old.jpg")
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.checked, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(fake.writes, [["old.jpg"]])
        XCTAssertTrue(result.cleanup.isEmpty)
    }

    func testContinuousChangeHoldsAVisualCopyOnlyUntilStable() async throws {
        fake.add("plain.jpg", id: "unstable")
        fake.items["unstable"]?.asset.edited = true
        fake.items["unstable"]?.files[.edit] = Fixtures.original("plain.jpg")
        fake.onRead = { [weak fake] id, part in
            if part == .edit { fake?.items[id]?.asset.revision = UUID().uuidString }
        }
        let small = try smallerJPEG("plain.jpg")
        try Data(contentsOf: small).write(to: source.root.appendingPathComponent("copy.jpg"))
        let held = await scan()
        XCTAssertEqual(held.phase, .partial)
        XCTAssertTrue(held.issues.isEmpty)
        XCTAssertEqual(held.retryCount, 0)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertEqual(held.targets, 0)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertTrue(held.cleanup.isEmpty)
        fake.onRead = nil
        let next = await scan()
        XCTAssertEqual(next.skipped, 1)
        XCTAssertEqual(next.phase, .complete)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testChangingNativeCannotSplitOrDuplicatePair() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.onRead = { [weak fake] id, _ in fake?.items[id]?.asset.revision = UUID().uuidString }
        try disk.put("a/a.jpg", "paired.jpg")
        try disk.put("a/a.mov", "paired.mov")
        let held = await scan()
        XCTAssertEqual(held.phase, .partial)
        XCTAssertTrue(held.issues.isEmpty, "\(held.issues)")
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertTrue(held.cleanup.isEmpty)
        fake.onRead = nil
        let next = await scan()
        XCTAssertEqual(next.skipped, 2)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testMovieHashChangesDuringDemandRead() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 20
        fake.onRead = { [weak fake] id, _ in fake?.items[id]?.asset.revision = "2" }
        try disk.put("a/renamed.mp4", "above.mov")
        let held = await scan()
        XCTAssertTrue(held.issues.isEmpty, "\(held.issues)")
        XCTAssertEqual(held.targets, 0)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertEqual(held.phase, .partial)
        fake.onRead = nil
        let next = await scan()
        XCTAssertEqual(next.skipped, 1)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSameNameMovieChangesDuringMetadataRead() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 20
        fake.onRead = { [weak fake] id, _ in fake?.items[id]?.asset.revision = "2" }
        let url = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: url) + Data([0])).write(to: url)
        let held = await scan()
        XCTAssertEqual(held.phase, .partial)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertTrue(held.issues.isEmpty, "\(held.issues)")
        XCTAssertTrue(fake.writes.isEmpty)
        fake.onRead = nil
        let stable = await scan()
        XCTAssertEqual(stable.decisions[SkipReason.sameVideo.rawValue], 1)
    }

    func testExactWinnerChangesBeforeAssociationUsesAnotherMatch() async throws {
        fake.add("plain.jpg", id: "first")
        fake.add("plain.jpg", id: "second")
        _ = await scan()
        try disk.put("a/copy.jpg")
        fake.beforeLookup = { [weak fake] id in
            if id == "first" { fake?.items[id] = nil }
        }
        let result = await scan()
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(try store.links().map(\.target), ["second"])
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testVideoShortcutDoesNotBlameTheSourceForADeletedTarget() async throws {
        fake.add("above.mov", id: "movie")
        _ = await scan()
        try disk.put("a/renamed.mp4", "above.mov")
        fake.beforeLookup = { [weak fake] id in fake?.items[id] = nil }
        let held = await scan()
        XCTAssertTrue(held.issues.isEmpty, "\(held.issues)")
        XCTAssertEqual(held.phase, .partial)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUndatedReplacementCannotConfirmAnOldOriginal() async throws {
        fake.add("plain.jpg", id: "undated")
        fake.items["undated"]?.asset.revision = nil
        fake.onRead = { [weak fake] id, _ in
            fake?.items[id]?.files[.original] = Fixtures.samples.appendingPathComponent("images/cc-01-1-metadata.jpg")
        }
        try disk.put("a/copy.jpg")
        let held = await scan()
        XCTAssertEqual(held.phase, .partial)
        XCTAssertTrue(held.issues.isEmpty)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testGoneUnmeasuredMovieDoesNotHoldAnUnrelatedVideo() async throws {
        fake.reportsSizes = false
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 20
        fake.onRead = { [weak fake] id, _ in fake?.items[id] = nil }
        try disk.put("a/unrelated.mp4", "below.mov")
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.phase, .complete)
    }

    func testNativeDisappearingOnMotionReadIsNotReportedPresent() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        fake.add("plain.jpg", id: "anchor")
        try disk.put("a/a.jpg", "paired.jpg")
        try disk.put("a/a.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 2)
        fake.items["live"]?.asset.revision = "2"
        fake.onRead = { [weak fake] id, part in if part == .motion { fake?.items[id] = nil } }
        let held = await scan()
        XCTAssertEqual(held.relationships["live"]?.photos, .unknown)
        XCTAssertEqual(held.phase, .partial)
        XCTAssertTrue(held.issues.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertEqual(try store.links().count, 2)
    }

    func testRemovalAfterDigestHoldsTheMatchingSource() async throws {
        fake.add("plain.jpg", id: "gone")
        try disk.put("a/copy.jpg")
        fake.beforeLookup = { [weak fake] id in fake?.items[id] = nil }
        let result = await scan()
        XCTAssertEqual(result.phase, .partial)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(try store.links().isEmpty)
    }

    func testSameDateDifferentRolesCannotUseOldResults() async throws {
        fake.add("plain.jpg", id: "changed")
        fake.items["changed"]?.asset.edited = true
        fake.items["changed"]?.files[.edit] = Fixtures.original("plain.jpg")
        fake.onRead = { [weak fake] id, part in
            if part == .edit {
                fake?.items[id]?.asset.edited = false
                fake?.items[id]?.files = [.original: Fixtures.samples.appendingPathComponent("images/cc-01-1-metadata.jpg")]
            }
        }
        try disk.put("a/old.jpg")
        let result = await scan()
        XCTAssertEqual(result.targets, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testDisappearingMovieHoldsOnlyAConfirmedDigest() async throws {
        fake.add("above.mov", id: "movie")
        fake.items["movie"]?.asset.duration = 20
        fake.onRead = { [weak fake] id, _ in fake?.items[id] = nil }
        try disk.put("a/renamed.mp4", "above.mov")
        let result = await scan()
        XCTAssertEqual(result.targets, 0)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.phase, .partial)
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testUnmeasuredEditDisappearingDoesNotBlockOtherMovies() async throws {
        fake.reportsSizes = false
        fake.add("above.mov", id: "edit")
        fake.items["edit"]?.asset.edited = true
        fake.items["edit"]?.files[.edit] = Fixtures.original("below.mov")
        fake.onRead = { [weak fake] id, part in
            if part == .edit { fake?.items[id] = nil }
        }
        try disk.put("a/unrelated.mp4", "equal.mov")
        try disk.put("b/another.mp4", "missing-time.mov")
        let result = await scan([source, other])
        XCTAssertEqual(result.targets, 2)
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testLossOfVideoAliasHoldsAllRenamedCopies() async throws {
        fake.add("above.mov", id: "movie")
        let original = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: original) + Data([0, 1])).write(to: original)
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        // Both historical versions of this same path are valid aliases.
        for version in 1...2 {
            if version == 2 {
                try (Data(contentsOf: original) + Data([2])).write(to: original)
                let updated = await scan()
                XCTAssertEqual(updated.skipped, 1)
            }
            for name in ["one", "two"] {
                try FileManager.default.copyItem(at: original, to: other.root.appendingPathComponent("\(name)-\(version).mov"))
            }
        }
        XCTAssertEqual(try store.links().count, 2)
        fake.beforeLookup = { [weak fake] id in fake?.items[id] = nil }
        let held = await scan([other])
        XCTAssertEqual(held.phase, .partial)
        XCTAssertEqual(held.skipped, 0)
        XCTAssertTrue(held.issues.isEmpty)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testSecondStableNativeCanProveThePair() async throws {
        for id in ["first", "second"] { fake.add("paired.jpg", id: id, paired: "paired.mov") }
        try disk.put("a/a.jpg", "paired.jpg")
        try disk.put("a/a.mov", "paired.mov")
        fake.onRead = { [weak fake] id, part in
            if id == "first" && part == .motion { fake?.items[id] = nil }
        }
        let result = await scan()
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(try store.links().map(\.target), ["second", "second"])
        XCTAssertTrue(fake.writes.isEmpty)
    }
    func testUndatedDemandVideoCannotConfirmOldContent() async throws {
        fake.add("above.mov", id: "long")
        fake.items["long"]?.asset.duration = 22
        fake.items["long"]?.asset.revision = nil
        fake.onRead = { [weak fake] id, _ in
            fake?.items[id]?.files[.original] = Fixtures.original("below.mov")
        }
        try disk.put("a/renamed.mp4", "above.mov")
        let result = await scan()
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.phase, .partial)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.targets, 0)
        XCTAssertTrue(try store.links().isEmpty)
    }
    func testRejectedLengthCannotCreateAnExactLink() async throws {
        fake.reportsSizes = false
        fake.add("plain.jpg", id: "oversized")
        fake.items["oversized"]?.asset.resourceSizes = [.original: Resource.temporaryLimit + 1]
        fake.digestOnly = { _, _ in try Resource(Fixtures.original("plain.jpg")).contentID() }
        try disk.put("a/copy.jpg")
        let result = await scan()
        XCTAssertTrue(result.issues.contains { $0.stage == .library && $0.code == .unverified })
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(try store.links().isEmpty)
    }

    func testRealParserIssueSurvivesLossOfTheFallbackVideo() async throws {
        fake.reportsSizes = false
        fake.add("corrupt.mov", id: "movie")
        fake.items["movie"]?.asset.duration = 60
        try disk.put("a/input.mov", "corrupt.mov")
        fake.beforeLookup = { [weak fake] id in
            fake?.beforeLookup = { [weak fake] _ in fake?.items[id] = nil }
        }
        let result = await scan()
        XCTAssertEqual(result.processed, 1)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertTrue(result.issues.contains { $0.stage == .read && ($0.code == .invalidMedia || $0.code == .videoRead) })
        XCTAssertTrue(fake.writes.isEmpty)
    }
}
