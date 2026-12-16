import XCTest

final class CleanupTests: SyncTestCase {
    // Use two real resource pairs with distinct embedded Live Photo identifiers.
    private func twoGroups() async throws -> [CleanupGroup] {
        fake.add("paired.jpg", id: "A", paired: "paired.mov")
        fake.add("paired.mov", id: "first")
        fake.add("paired.jpg", id: "second")
        fake.add("paired.jpg", id: "B", paired: "paired.mov")
        fake.add("paired.mov", id: "third")
        let pair = try disk.secondPair(in: "library")
        fake.items["B"]?.files = [.original: pair.photo, .motion: pair.movie]
        fake.items["third"]?.files[.original] = pair.movie
        let result = await scan()
        XCTAssertEqual(result.cleanup.count, 2)
        XCTAssertEqual(result.cleanupCount, 3)
        XCTAssertTrue(fake.writes.isEmpty)
        return result.cleanup
    }

    private func selectionWithUndatedNeighbor() async throws -> [CleanupGroup] {
        fake.add("paired.jpg", id: "keep", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        let other = try disk.secondPair(in: "elsewhere")
        fake.add("paired.jpg", id: "neighbor", paired: "paired.mov")
        fake.items["neighbor"]?.asset.revision = nil
        fake.items["neighbor"]?.files = [.original: other.photo, .motion: other.movie]
        let review = await scan()
        XCTAssertEqual(review.cleanup.flatMap(\.old).map(\.id), ["old"])
        XCTAssertTrue(fake.writes.isEmpty)
        return review.cleanup
    }

    func testIdentifiableUndatedNeighborDoesNotBlockReviewedCleanup() async throws {
        let selection = try await selectionWithUndatedNeighbor()
        try await restart()
        let result = await clean(selection)
        XCTAssertEqual(result.retired, 1)
        XCTAssertEqual(fake.deletedIDs, ["old"])
        XCTAssertEqual(Set(fake.items.keys), ["keep", "neighbor"])
    }

    func testUndatedNeighborMustStillHaveADifferentIdentityAtCleanup() async throws {
        let selection = try await selectionWithUndatedNeighbor()
        fake.denied["neighbor"] = [.original]
        let unavailable = await clean(selection)
        XCTAssertEqual(unavailable.retired, 0)
        fake.denied.removeAll()
        for name in ["plain.jpg", "paired.jpg"] {
            fake.items["neighbor"]?.files[.original] = Fixtures.original(name)
            let unresolved = await clean(selection)
            XCTAssertEqual(unresolved.retired, 0)
            XCTAssertNil(unresolved.pending)
            XCTAssertTrue(fake.writes.isEmpty)
        }
    }

    func testChangeDuringUndatedNeighborVerificationStopsSubmission() async throws {
        let selection = try await selectionWithUndatedNeighbor()
        fake.beforeWrite = { [weak fake] in fake?.items["neighbor"]?.asset.revision = "changed" }
        let result = await clean(selection)
        XCTAssertEqual(fake.items["neighbor"]?.asset.revision, "changed")
        XCTAssertEqual(result.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUndatedNeighborChangingOriginalWithoutATimestampStopsSubmission() async throws {
        let selection = try await selectionWithUndatedNeighbor()
        fake.beforeWrite = { [weak fake] in
            fake?.items["neighbor"]?.files[.original] = Fixtures.original("paired.jpg")
        }
        let result = await clean(selection)
        XCTAssertNil(result.pending)
        XCTAssertEqual(result.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testUndatedLiveDuplicatesRequireFreshUnchangedMembersThroughSubmission() async throws {
        for id in ["first", "other"] {
            fake.add("paired.jpg", id: id, paired: "paired.mov")
            fake.items[id]?.asset.revision = nil
        }
        let preview = await scan()
        XCTAssertEqual(preview.cleanupCount, 1)
        let group = try XCTUnwrap(preview.cleanup.first)
        let victim = try XCTUnwrap(group.old.first)
        let copy = try disk.put("library/new.mov", "paired.mov")
        fake.items[victim.id]?.files[.motion] = copy
        let changed = await clean(preview.cleanup)
        XCTAssertEqual(changed.retired, 0)
        let updated = await scan()
        XCTAssertEqual(updated.cleanupCount, 1)
        fake.add("paired.jpg", id: "new", paired: "paired.mov")
        let expanded = await clean(updated.cleanup)
        XCTAssertEqual(expanded.retired, 0)
        fake.items["new"] = nil
        fake.denied[victim.id] = [.motion]
        let missing = await clean(updated.cleanup)
        XCTAssertEqual(missing.retired, 0)
        fake.denied.removeAll()
        fake.beforeWrite = { [weak fake] in
            fake?.items[group.target.id]?.files[.motion] = copy
        }
        let late = await clean(updated.cleanup)
        XCTAssertEqual(late.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
        fake.beforeWrite = nil
        let final = await scan()
        let result = await clean(final.cleanup)
        XCTAssertEqual(result.retired, 1)
        XCTAssertEqual(fake.deletedIDs, [victim.id])
        try disk.put("a/paired.jpg", "paired.jpg")
        try disk.put("a/paired.mov", "paired.mov")
        let resumed = await scan()
        XCTAssertEqual(resumed.phase, .complete)
        XCTAssertEqual(resumed.skipped, 2)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testMissingVersionNeverAuthorizesASingleTargetOrStandaloneVictim() async throws {
        fake.add("paired.jpg", id: "keep", paired: "paired.mov")
        fake.add("paired.mov", id: "old")
        let ready = await scan()
        XCTAssertEqual(ready.cleanupCount, 1)
        for id in ["keep", "old"] {
            fake.items[id]?.asset.revision = nil
            let refused = await clean(ready.cleanup)
            XCTAssertEqual(refused.retired, 0)
            let fresh = await scan()
            XCTAssertTrue(fresh.cleanup.isEmpty)
            XCTAssertTrue(fake.writes.isEmpty)
            fake.items[id]?.asset.revision = "1"
        }
    }

    func testLateBatchSuccessDeletesExactlyTheReviewedItemsOnce() async throws {
        let selected = try await twoGroups()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        fake.didStart = { for await _ in gate.stream {} }
        let overdue = await clean(selected, timeout: .milliseconds(200))
        XCTAssertEqual(overdue.pending, .removal)
        try disk.put("a/new.mov", "above.mov")
        let blocked = await scan()
        XCTAssertEqual(blocked.pending, .removal)
        XCTAssertEqual(fake.physicalWrites, 1)
        gate.continuation.finish()
        try await restart()
        fake.didStart = nil
        XCTAssertEqual(Set(fake.deletedIDs), ["first", "second", "third"])
        XCTAssertEqual(Set(fake.items.keys), ["A", "B"])
        let next = await scan()
        XCTAssertEqual(next.imported, 1)
        XCTAssertTrue(next.cleanup.isEmpty)
        XCTAssertEqual(fake.physicalWrites, 2)
    }

    func testPauseBetweenClickAndSystemSubmissionCancelsWholeBatch() async throws {
        let selected = try await twoGroups()
        let click = RunPermit(id: "review", cleanup: selected, submittedRemoval: {}) { _, _ in }
        fake.beforeWrite = click.stop
        let result = await SyncRound(store: store, library: fake, encoder: encoder, permit: click).run(sources: [])
        XCTAssertNil(result.pending)
        XCTAssertEqual(result.retired, 0)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testOneInvalidItemRejectsTheWholeSelection() async throws {
        let groups = try await twoGroups()
        func rejected(_ selection: [CleanupGroup], line: UInt = #line) async {
            let state = await clean(selection)
            XCTAssertEqual(state.phase, .action, line: line)
            XCTAssertTrue(fake.writes.isEmpty, line: line)
        }
        await rejected(groups + groups)
        fake.sharedIDs.insert("third")
        await rejected(groups)
        fake.sharedIDs.removeAll()
        fake.items["third"]?.asset.edited = true
        await rejected(groups)
        fake.items["third"]?.asset.edited = false
        fake.items["third"]?.files[.original] = Fixtures.original("above.mov")
        await rejected(groups)
        let original = fake.items["B"]?.files[.motion]
        fake.items["third"]?.files[.original] = original
        fake.beforeWrite = { [weak fake] in fake?.sharedIDs.insert("third") }
        await rejected(groups)
        fake.sharedIDs.removeAll()
        fake.beforeWrite = { [weak fake] in fake?.items["first"]?.asset.revision = "changed" }
        await rejected(groups)
        fake.items["first"]?.asset.revision = "1"
        fake.beforeWrite = { [weak fake] in fake?.add("paired.jpg", id: "new", paired: "paired.mov") }
        await rejected(groups)
        XCTAssertNotNil(fake.items["new"])
    }

    func testMissingOldItemAndMissingTargetInvalidateOnlyTheirCandidates() async throws {
        _ = try await twoGroups()
        fake.items["first"] = nil
        fake.items["B"] = nil
        let next = await scan()
        XCTAssertEqual(next.cleanup.flatMap(\.old).map(\.id), ["second"])
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testCleanupRechecksOriginalBytesEvenWhenTheCatalogLooksUnchanged() async throws {
        let groups = try await twoGroups()
        let copy = try disk.put("library/visually-identical.jpg", "paired.jpg")
        try (Data(contentsOf: copy) + Data([0])).write(to: copy)
        fake.items["second"]?.files[.original] = copy
        let result = await clean(groups)
        XCTAssertEqual(result.phase, .action)
        XCTAssertEqual(result.retired, 0)
        XCTAssertNil(result.pending)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(fake.deletedIDs.isEmpty)

        fake.items["second"]?.files[.original] = Fixtures.original("paired.jpg")
        try disk.put("a/next.mov", "above.mov")
        let next = await scan()
        XCTAssertEqual(next.imported, 1)
        XCTAssertEqual(next.cleanupCount, 3)
        XCTAssertTrue(fake.deletedIDs.isEmpty)
    }

    func testLostLocalConfirmationNeverReplaysTheBatch() async throws {
        let groups = try await twoGroups()
        let lock = try SQLiteFixture(disk.database)
        fake.beforeCallback = { lock.execute("BEGIN IMMEDIATE") }
        let interrupted = await clean(groups)
        XCTAssertEqual(interrupted.pending, .removal)
        XCTAssertEqual(Set(fake.items.keys), ["A", "B"])
        lock.execute("ROLLBACK")
        fake.beforeCallback = nil
        try await restart()
        let next = await scan()
        XCTAssertEqual(next.pending, .removal)
        XCTAssertEqual(fake.physicalWrites, 1)
    }

    func testUnknownRemovalBlocksWritesEvenWhenOldItemsDisappear() async throws {
        let groups = try await twoGroups()
        fake.result = .unknown
        let result = await clean(groups)
        XCTAssertEqual(result.pending, .removal)
        try await restart()
        for id in ["first", "second", "third"] { fake.items[id] = nil }
        try disk.put("a/new.mov", "above.mov")
        fake.result = nil
        let pending = await scan()
        XCTAssertEqual(pending.headline, "等待 Photos 确认")
        XCTAssertEqual(pending.pending, .removal)
        XCTAssertEqual(fake.physicalWrites, 1)
    }
}
