import XCTest

final class RelationshipTests: SyncTestCase {
    func testSkippedOriginalSurvivesRemovalAndRename() async throws {
        fake.add("plain.jpg", id: "outside")
        let file = try disk.put("a/first.jpg")
        let found = await scan()
        XCTAssertEqual(found.skipped, 1)
        fake.items.removeAll()
        try FileManager.default.moveItem(at: file, to: other.root.appendingPathComponent("again.jpg"))
        try await restart()
        let result = await scan([other])
        XCTAssertEqual(result.targets, 0)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testMissingVisualWinnerStillAllowsUpgrade() async throws {
        fake.add("plain.jpg", id: "outside")
        let small = try smallerJPEG("plain.jpg")
        let copy = source.root.appendingPathComponent("copy.jpg")
        try Data(contentsOf: small).write(to: copy)
        let found = await scan()
        XCTAssertEqual(found.decisions["视觉匹配且尺寸覆盖"], 1)
        fake.items.removeAll()
        try await restart()
        let otherSmall = other.root.appendingPathComponent("other.jpg")
        try (Data(contentsOf: small) + Data([1])).write(to: otherSmall)
        let matches = await scan([source, other])
        XCTAssertEqual(matches.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 0)
        let better = try disk.put("b/better.jpg")
        try (Data(contentsOf: better) + Data([1])).write(to: better)
        let extra = await scan([other])
        XCTAssertEqual(extra.targets, 1)
        XCTAssertTrue(extra.cleanup.isEmpty)
        XCTAssertEqual(fake.writes, [["better.jpg"]])
    }

    func testOriginalItselfMatchesDeletedVisualRepresentative() async throws {
        fake.add("plain.jpg", id: "external")
        let small = try smallerJPEG("plain.jpg")
        try Data(contentsOf: small).write(to: source.root.appendingPathComponent("copy.jpg"))
        let prior = await scan()
        XCTAssertEqual(prior.decisions["视觉匹配且尺寸覆盖"], 1)
        fake.items.removeAll()
        try await restart()
        try disk.put("b/original.jpg")
        let result = await scan([other])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
        let links = try store.links()
        XCTAssertEqual(links.map(\.target), ["external", "external"])
    }

    func testVisualLinkWithTemporarilyUnavailableTargetWaits() async throws {
        fake.add("plain.jpg", id: "external")
        let small = try smallerJPEG("plain.jpg")
        try Data(contentsOf: small).write(to: source.root.appendingPathComponent("copy.jpg"))
        let first = await scan()
        XCTAssertEqual(first.skipped, 1)
        fake.items["external"]?.asset.revision = "2"
        fake.denied["external"] = [.original]
        try await restart()
        let locked = await scan()
        XCTAssertFalse(locked.issues.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
        fake.denied = [:]
        let retry = await scan()
        XCTAssertEqual(retry.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSameNameSkipSurvivesRename() async throws {
        fake.add("above.mov", id: "movie")
        let file = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: file) + Data([0, 1])).write(to: file)
        let found = await scan()
        XCTAssertEqual(found.decisions["同名视频且无明确冲突"], 1)
        fake.items.removeAll()
        try FileManager.default.moveItem(at: file, to: source.root.appendingPathComponent("renamed.mov"))
        try await restart()
        let result = await scan()
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSkippedLivePairIsNotRecreatedAfterRemoval() async throws {
        fake.add("paired.jpg", id: "live", paired: "paired.mov")
        try disk.put("a/first.jpg", "paired.jpg")
        try disk.put("a/first.mov", "paired.mov")
        let found = await scan()
        XCTAssertEqual(found.skipped, 2)
        fake.items.removeAll()
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.targets, 0)
        XCTAssertEqual(next.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 0)
    }
    func testLastCopyAndIncompleteScan() async throws {
        fake.add("plain.jpg", id: "target")
        let a = try disk.put("a/a.jpg")
        let b = try disk.put("b/b.jpg")
        let both = await scan([source, other])
        XCTAssertEqual(both.relationships["target"]?.disk, .present)
        try FileManager.default.removeItem(at: a)
        let partial = await scan([source])
        XCTAssertEqual(partial.relationships["target"]?.disk, .unknown)
        let remaining = await scan([source, other])
        XCTAssertEqual(remaining.relationships["target"]?.disk, .present)
        let gone = try disk.directory("offline").appendingPathComponent("backup")
        moveSource(other.root, to: gone)
        let incomplete = await scan([source, other])
        XCTAssertEqual(incomplete.relationships["target"]?.disk, .unknown)
        moveSource(gone, to: other.root)
        try FileManager.default.removeItem(at: b)
        let absent = await scan([source, other])
        XCTAssertEqual(absent.relationships["target"]?.disk, .missing)
        XCTAssertEqual(absent.relationships["target"]?.photos, .present)
        fake.items.removeAll()
        let hidden = await scan([source, other])
        XCTAssertEqual(hidden.relationships["target"]?.photos, .missing)
        XCTAssertEqual(hidden.relationships["target"]?.disk, .missing)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testRetiredRepresentativeCannotBlockUnrelatedPhoto() async throws {
        // b covers a, c covers b. Only b would suppress a.
        try await putSimilarityChain("plain.jpg")
        let old = fake.add("plain.jpg", id: "old")
        let keeper = fake.add("plain.jpg", id: "keeper")
        var details = [String: PhotoDetail]()
        for (name, asset) in [("b",old),("c",keeper)] {
            let url = source.root.appendingPathComponent(name + ".jpg")
            let file = try SourceFile(folder: source, url: url, kind: .photo)
            let value = try store.cached(file.fileKey, part: .original, version: file.stamp)
            let bytes = try Resource(url).contentID()
            details[asset.id] = PhotoDetail(try XCTUnwrap(value.previous), bytes: bytes.byteCount)
            try store.saveInfo(try XCTUnwrap(value.info), key: asset.key, part: .original, version: asset.revision)
            try store.savePrint(value.previous, key: asset.key, part: .original, version: asset.revision)
            try store.saveContent(bytes, key: asset.key, part: .original, version: asset.revision)
            let record = FileLink(path: file.fileKey, stamp: file.stamp, target: asset.id, role: .still,
                                  basis: .imported, content: bytes)
            try store.link([record], asset: asset)
            try store.rememberRepresentative(asset)
            fake.items[asset.id]?.files[.original] = url
        }
        let upgrade = PhotoUpgrade(winner: try Resource(fake.items["keeper"]!.files[.original]!).contentID(),
                                   old: ["old": try Resource(fake.items["old"]!.files[.original]!).contentID()])
        let group = CleanupGroup(target: keeper, old: [old], evidence: .photo(upgrade, details: details))
        let deletion = Change.remove([group], natives: NativeSnapshot([], library: fake), confirmingEdits: false)
        let result = try await LibraryWriter(store, fake).submit(deletion)
        XCTAssertEqual(result, .saved(nil))
        try await restart()
        try FileManager.default.copyItem(at: source.root.appendingPathComponent("b.jpg"),
                                         to: other.root.appendingPathComponent("copy.jpg"))
        fake.items.removeAll()
        let next = await scan([source,other])
        XCTAssertEqual(next.targets, 1)
        XCTAssertEqual(fake.writes.last, ["a.jpg"])
        XCTAssertEqual(next.skipped, 1)
    }
    func testDeletedExactLiveDoesNotReappearOverRemainingSmallerPair() async throws {
        fake.add("paired.jpg", id: "higher", paired: "paired.mov")
        let bigger = try disk.put("a/high.jpg", "paired.jpg")
        try (Data(contentsOf: bigger) + Data(count: 200)).write(to: bigger)
        fake.items["higher"]?.files[.original] = bigger
        try disk.put("a/clip.mov", "paired.mov")
        let first = await scan()
        XCTAssertEqual(first.skipped, 2)
        fake.items["higher"] = nil
        fake.add("paired.jpg", id: "smaller", paired: "paired.mov")
        try await restart()
        let repeated = await scan()
        XCTAssertEqual(repeated.skipped, 2)
        XCTAssertEqual(repeated.targets, 0)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testDeletedVideoRetainsItsOwnHashAlongsideDifferentSameNameFile() async throws {
        fake.add("above.mov", id: "same")
        let sourceFile = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: sourceFile) + Data([0,1])).write(to: sourceFile)
        let prior = await scan()
        XCTAssertEqual(prior.skipped, 1)
        fake.items.removeAll()
        try await restart()
        try disk.put("b/different.mov", "above.mov")
        let result = await scan([other])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testSameNameAliasAppliesToNestedCopyInSameRound() async throws {
        fake.add("above.mov", id: "same")
        let sourceFile = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: sourceFile) + Data([0,1])).write(to: sourceFile)
        let nested = try disk.directory("a/nested")
        try FileManager.default.copyItem(at: sourceFile, to: nested.appendingPathComponent("renamed.mov"))
        let result = await scan()
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 0)
    }

    func testUnavailableSameNameMovieDoesNotCreateAnAlias() async throws {
        fake.add("above.mov", id: "same")
        fake.items["same"]?.asset.duration = 45
        fake.denied["same"] = [.original]
        let sourceFile = try disk.put("a/above.mov", "above.mov")
        try (Data(contentsOf: sourceFile) + Data([0,1])).write(to: sourceFile)
        let unavailable = await scan()
        XCTAssertFalse(unavailable.issues.isEmpty)
        XCTAssertTrue(try store.links().isEmpty)
        XCTAssertEqual(fake.physicalWrites, 0)
        fake.denied = [:]
        try await restart()
        let restored = await scan()
        XCTAssertEqual(restored.skipped, 1)
        XCTAssertEqual(try store.links().first?.basis, .sameVideo)
    }
}
