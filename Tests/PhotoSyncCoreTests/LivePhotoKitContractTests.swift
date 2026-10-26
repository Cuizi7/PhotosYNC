import XCTest
import Photos
@testable import PhotoSyncCore

final class LivePhotoKitContractTests: XCTestCase {
    func testOrdinaryOwnImportDoesNotRepeatSourceIdentification() async throws {
        for mode in ["negative", "positive", "long-video", "frozen-source", "reopen", "insert-before-success", "insert-after-success", "history-insert"] {
            try await assertOwnImportScenario(mode, reuse: true)
        }
    }
    func testOwnedPendingPlaceholderDoesNotRaceInventoryRead() async throws {
        try await assertOwnImportScenario("insert-while-reading", reuse: true)
    }
    func testCatalogCatchupPreservesOwnPureInsertion() async throws {
        try await assertOwnImportScenario("catalog-catchup", reuse: true)
    }
    func testOwnImportCannotHideChangesOrUnconfirmedResults() async throws {
        for mode in ["changed-before-success", "deleted-before-success", "unknown-before-success", "history-reset", "history-update", "unconfirmed", "reopen-unconfirmed", "unknown-after-placeholder", "checkpoint-only", "revision-changed", "native", "ambiguous", "wrong-epoch", "missing", "unresolved", "stamp-mismatch"] {
            try await assertOwnImportScenario(mode, reuse: false)
        }
    }
    private func assertOwnImportScenario(_ mode: String, reuse: Bool) async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let db = f.root.appendingPathComponent("own.sqlite"), store = try SyncStore(url: db)
        let source = try await store.registerSource(url: f.root), stamp = FileStamp(size: 1, modifiedNanoseconds: 1)
        let kind: MediaKind = mode == "long-video" ? .video : .image
        let metadata = MediaMetadata(filename: "fixture", kind: kind, captureSecond: nil, rawCaptureTime: nil, make: nil, model: nil, width: nil, height: nil, duration: kind == .video ? 20 : nil)
        let file = SourceFile(sourceID: source, relativePath: "photo.jpg", url: f.photo, stamp: stamp, metadata: metadata)
        let id = try await store.save(file, decision: .importNew), attempt = UUID()
        let ref = LivePhotoResourceRef.source(fileID: id, stamp: stamp)
        let inspection: LivePhotoInspection = mode == "unresolved" ? .unresolved("synthetic") : mode == "long-video" ? .excludedByDuration : ["positive", "frozen-source"].contains(mode) ? .identified(.init(contentIdentifier: "own-pair", role: .photo)) : .noIdentifier
        if mode != "missing" {
            try await store.saveLivePhotoObservation(.init(resource: mode == "stamp-mismatch" ? .source(fileID: id, stamp: .init(size: 2, modifiedNanoseconds: 2)) : ref, inspection: inspection))
        }
        f.gateway.attachIndexStore(store)
        let context = try await f.gateway.livePhotoLibraryContext()
        try await store.ensureLivePhotoInventory(context: context)
        try await store.beginAttempt(fileID: id, attemptID: attempt)
        if mode == "frozen-source" { try await store.saveLivePhotoObservation(.init(resource: ref, inspection: .noIdentifier)) }
        let created: String
        if mode == "checkpoint-only" {
            created = "created"
            try store.checkpointPlaceholder(fileID: id, attemptID: attempt, identifier: created)
        } else if mode == "unknown-after-placeholder" {
            f.lifecycle.failureAfterPlaceholder = PhotoKitGatewayError.resultUnknown("synthetic")
            do {
                _ = try await f.gateway.create(fileURL: f.photo, kind: kind, expectedGeneration: f.generation) {
                    try store.checkpointPlaceholder(fileID: id, attemptID: attempt, identifier: $0)
                }
                XCTFail("Expected unknown submission result")
            } catch { XCTAssertEqual((error as? PhotoKitGatewayError)?.recoveryEvidence, .unknown) }
            created = "created"
        } else {
            created = try await f.gateway.create(fileURL: f.photo, kind: kind, expectedGeneration: f.generation) {
                try store.checkpointPlaceholder(fileID: id, attemptID: attempt, identifier: $0)
            }
        }
        let asset = livePhotoAsset(context: context, id: created, kind: kind)
        if mode == "insert-before-success" || mode == "insert-while-reading" {
            f.lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [.init(identifier: created, candidates: [cloudCandidate(created)])], changedAssets: [])
            f.gateway.recordLibraryChangeForTesting(); _ = try await f.gateway.candidateSnapshot()
            try await store.enqueueLivePhotoAssets(context: context, assets: [asset])
            let summary = try await store.livePhotoInventorySummary(context: context)
            XCTAssertEqual(summary.previouslyProcessed, 0, "A placeholder is not success")
        }
        if mode == "changed-before-success" { try store.recordLivePhotoChanges(context: context, changed: [created], deleted: []) }
        if mode == "deleted-before-success" { try store.recordLivePhotoChanges(context: context, changed: [], deleted: [created]) }
        if mode == "unknown-before-success" { f.gateway.invalidateObservationContinuity() }
        if mode == "history-reset" { try store.rebaseLivePhotoHistory(context: context, expectedVersion: 0, baseline: Data([1])) }
        if mode == "insert-while-reading" {
            let reader = FixtureLivePhotoGateway(context: context, assets: [asset], root: f.root)
            let inventory = LivePhotoInventoryCoordinator(store: store, photos: reader, metadata: InventoryMetadata())
            try await inventory.resumeInitialInventory()
            let gate = InventoryReadGate(), finished = OwnImportWorkerProbe()
            await reader.holdNextRead(gate)
            let task = Task { let value = try await inventory.processNextInventoryItem(now: Date()); await finished.finish(); return value }
            let startedOrFinished = await engineEventually { let entered = await gate.entered, done = await finished.done; return entered || done }
            XCTAssertTrue(startedOrFinished)
            try await store.markImported(fileID: id, attemptID: attempt, identifier: created)
            await gate.release(); _ = try await task.value
            let reads = await reader.resourceReads
            XCTAssertEqual(reads, 0, "An owned pending placeholder must wait locally for the success checkpoint")
        }
        let unconfirmed = ["unconfirmed", "reopen-unconfirmed", "unknown-after-placeholder"].contains(mode)
        if !unconfirmed && mode != "insert-while-reading" { try await store.markImported(fileID: id, attemptID: attempt, identifier: created) }
        if mode == "insert-after-success" {
            try await store.enqueueLivePhotoAssets(context: context, assets: [asset])
            f.lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [.init(identifier: created, candidates: [cloudCandidate(created)])], changedAssets: [])
            f.gateway.recordLibraryChangeForTesting(); _ = try await f.gateway.candidateSnapshot()
        }
        if mode == "history-insert" || mode == "history-update" {
            _ = try store.consumeLivePhotoHistoryRecord(context: context, expectedVersion: 0, token: Data([1]), changed: [created], deleted: [], inserted: mode == "history-insert" ? [created] : [])
        }
        if mode == "frozen-source" {
            XCTAssertEqual(try engineSQLInteger("SELECT COUNT(*) FROM live_photo_import_receipt WHERE content_identifier='own-pair' AND confirmed=1", at: db), 1)
        }
        let currentStore = mode == "reopen" || mode == "reopen-unconfirmed" ? try SyncStore(url: db) : store
        var current = asset
        if mode == "revision-changed" {
            try await store.enqueueLivePhotoAssets(context: context, assets: [asset])
            current = livePhotoAsset(context: context, id: created, revision: "r2")
        } else if mode == "native" { current = livePhotoAsset(context: context, id: created, isLivePhoto: true) }
        else if mode == "wrong-epoch" { current = livePhotoAsset(context: .init(id: context.id, epoch: context.epoch + 1), id: created) }
        else if mode == "ambiguous" { current = .init(context: context, assetID: created, revision: "r1", isLivePhoto: false, mediaKind: .image, resources: asset.resources + [.photos(contextID: context.id, assetID: created, resourceKey: "extra", revision: "r1")]) }
        try await currentStore.enqueueLivePhotoAssets(context: context, assets: [current])
        if mode == "unconfirmed" {
            let external = livePhotoAsset(context: context, id: "external")
            try await currentStore.enqueueLivePhotoAssets(context: context, assets: [external])
            let next = try await currentStore.nextLivePhotoInventoryItem(context: context, now: Date())
            XCTAssertEqual(next?.assetID, external.assetID, "A pending own submission holds only its exact asset")
        } else if mode == "reopen-unconfirmed" || mode == "unknown-after-placeholder" {
            let next = try await currentStore.nextLivePhotoInventoryItem(context: context, now: Date())
            XCTAssertEqual(next?.assetID, created, "Unknown or restarted attempts cannot leave an inventory hold")
            try await currentStore.markImported(fileID: id, attemptID: attempt, identifier: created)
        }
        XCTAssertEqual(try engineSQLInteger("SELECT COUNT(*) FROM live_photo_inventory_item WHERE status='sourceKnown'", at: db), reuse ? 1 : 0, mode)
        let rawEvidence = try await currentStore.livePhotoObservation(for: asset.resources[0])
        XCTAssertNil(rawEvidence, "A source receipt cannot be raw Photos evidence")
        if reuse {
            let reader = FixtureLivePhotoGateway(context: context, assets: [asset], root: f.root)
            let inventory = LivePhotoInventoryCoordinator(store: currentStore, photos: reader, metadata: InventoryMetadata())
            if mode == "catalog-catchup" {
                let gate = InventoryReadGate()
                await reader.useCatalogJournal(f.gateway); await reader.holdCatalog(gate, visual: false)
                let enumeration = Task { try await inventory.resumeInitialInventory() }
                let entered = await engineEventually { await gate.entered }; XCTAssertTrue(entered)
                f.lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [.init(identifier: created, candidates: [cloudCandidate(created)])], changedAssets: [])
                f.gateway.recordLibraryChangeForTesting(); _ = try await f.gateway.candidateSnapshot()
                await reader.advanceGeneration(); await gate.release(); try await enumeration.value
            } else { try await inventory.resumeInitialInventory() }
            _ = try await inventory.processNextInventoryItem(now: Date())
            let reads = await reader.resourceReads, summary = try await inventory.summary()
            XCTAssertEqual(reads, 0, mode); XCTAssertEqual(summary.previouslyProcessed, 1, mode)
        }
        if !unconfirmed {
            let success = try await currentStore.successIdentifier(of: id)
            XCTAssertEqual(success, created, "A rejected shortcut must not erase confirmed import success")
        }
    }

    func testCompletedInventoryBytesSurviveClassificationTimeoutAndAreReused() async throws {
        try await assertRetainedReadAfterClassification("neutral")
    }
    func testRetainedRawResultRejectsKnownAndUnknownChanges() async throws {
        for change in ["changed", "unknown"] { try await assertRetainedReadAfterClassification(change) }
    }
    func testRetainedRawResultCannotBypassAnotherCallersSmallerBudget() async throws {
        try await assertRetainedReadAfterClassification("neutral", smallerBudget: true)
    }
    func testCancellationWhileTakingRetainedRawResultDoesNotReturnBytes() async throws {
        try await assertRetainedReadAfterClassification("neutral", cancelReuse: true)
    }
    private func assertRetainedReadAfterClassification(_ change: String, smallerBudget: Bool = false, cancelReuse: Bool = false) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let diagnosticRows = LivePhotoDiagnosticRows(), diagnostics = IndexDiagnostics(sink: { diagnosticRows.append($0) })
        let cancellation = RetainedReadCancellationProbe()
        let raw = expectation(description: "physical read"), entered = expectation(description: "classification"), deadline = expectation(description: "classification deadline")
        let release = DispatchSemaphore(value: 0); defer { release.signal() }
        let expiry = InventoryReadGate(), requester = ControlledCloudRequester(started: raw, completeRepeated: true), lifecycle = LivePhotoKitLifecycle()
        lifecycle.initialAssets = [.init(identifier: "target", candidates: [cloudCandidate("target")])]
        let gateway = PhotoKitGateway(lifecycle: lifecycle,
            livePhotoRawReader: .init(requester: requester, storage: .init(root: root.appendingPathComponent("raw"))),
            livePhotoResourceIsCurrent: { _ in cancellation.check(); return true }, indexDiagnostics: diagnostics, classificationSleep: { _ in deadline.fulfill(); await expiry.hold() })
        _ = try await gateway.candidateSnapshot()
        let context = try await gateway.livePhotoLibraryContext(), budget = LivePhotoResourceBudget()
        let ref = LivePhotoResourceRef.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1")
        let task = Task { () -> Error? in
            do { _ = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: budget); return nil }
            catch { return error }
        }
        await fulfillment(of: [raw], timeout: 2)
        if change == "unknown" { lifecycle.nextChange = .reload }
        else { lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: change == "changed" ? [.init(identifier: "target", candidates: [cloudCandidate("target")])] : []) }
        lifecycle.changeHook = { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        gateway.recordLibraryChangeForTesting(); await fulfillment(of: [entered], timeout: 2)
        requester.finish(); await fulfillment(of: [deadline], timeout: 2)
        await expiry.release()
        let failure = await task.value
        XCTAssertEqual(failure as? LivePhotoReadDeferred, .classificationPending)
        XCTAssertEqual(budget.reservedBytes, 3, "Completed bytes stay owned while awaiting a bounded continuation")
        release.signal(); _ = try await gateway.candidateSnapshot()
        if cancelReuse {
            cancellation.arm()
            let cancelled = Task { () -> Error? in
                do { _ = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: budget); return nil }
                catch { return error }
            }
            let failure = await cancelled.value
            XCTAssertTrue(failure is CancellationError)
            XCTAssertEqual(budget.reservedBytes, 0)
            return
        }
        if smallerBudget {
            let other = LivePhotoResourceBudget(maxBytes: 2)
            do { _ = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: other); XCTFail("Retained bytes bypassed the caller's budget") }
            catch { XCTAssertEqual(error as? LivePhotoResourceReadError, .resourceLimit(bytes: 3)) }
            XCTAssertEqual(requester.requestCount, 2)
            XCTAssertEqual(budget.reservedBytes, 0); XCTAssertEqual(other.reservedBytes, 0)
            return
        }
        if change != "neutral" {
            do { _ = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: budget); XCTFail("Invalid retained result reused") }
            catch {
                if change == "changed" { XCTAssertEqual(error as? LivePhotoReadDeferred, .resourceChanged) }
                else { XCTAssertEqual(error as? PhotoKitGatewayError, .libraryChanged) }
            }
            XCTAssertEqual(requester.requestCount, 1)
            XCTAssertEqual(budget.reservedBytes, 0)
            return
        }
        var lease: LivePhotoResourceLease? = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: budget)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(lease).url), Data([1,2,3]))
        XCTAssertEqual(requester.requestCount, 1, "A neutral classification must not request the same resource again")
        lease = nil
        XCTAssertEqual(budget.reservedBytes, 0)
        diagnostics.flushObservations(force: true)
        let summary = try XCTUnwrap(diagnosticRows.values.last { $0["phase"] == "live-photo-summary" })
        XCTAssertEqual(summary["resource-read.completed"], "1")
        XCTAssertEqual(summary["retention.raw-retained"], "1")
        XCTAssertEqual(summary["retention.raw-reused"], "1")
    }

    func testNeutralObserverPreservesInventoryCommitWhileMixedChangedItemIsInvalidated() async throws {
        let f = try await inventoryFixture(count: 2)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lifecycle = LivePhotoKitLifecycle()
        lifecycle.initialAssets = ["asset-0", "asset-1"].map { .init(identifier: $0, candidates: [cloudCandidate($0)]) }
        let observer = PhotoKitGateway(lifecycle: lifecycle)
        try await observer.restoreInventoryContext(f.photos.context)
        observer.attachIndexStore(f.store)
        _ = try await observer.candidateSnapshot()
        lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [
            .init(identifier: "asset-0", candidates: [cloudCandidate("asset-0")], inputUnchanged: true,
                  livePhotoInputsUnchanged: true, assetContentChanged: false),
            .init(identifier: "asset-1", candidates: [cloudCandidate("asset-1")], assetContentChanged: true)
        ])
        let coordinator = LivePhotoInventoryCoordinator(store: f.store, photos: f.photos, metadata: MutatingInventoryMetadata {
            observer.recordLibraryChangeForTesting()
            _ = try await observer.candidateSnapshot()
        })
        try await coordinator.resumeInitialInventory()
        do { _ = try await coordinator.processNextInventoryItem(now: Date()) }
        catch { XCTFail("Neutral observer discarded a current read: \(error)") }
        let summary = try await coordinator.summary(), reads = await f.photos.resourceReads
        let refresh = try await f.store.livePhotoAssetsNeedingDescriptor(context: f.photos.context, now: Date(), limit: 8)
        XCTAssertEqual(summary.identified, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(refresh.map(\.assetID), ["asset-1"])
        let journal = try f.store.photosContentChanges(context: f.photos.context, assetIDs: ["asset-0", "asset-1"])
        XCTAssertEqual(journal, ["asset-1"], "Content obligations still survive the neutral fast path")
    }

    func testNewNotificationAfterClassificationMarkerDefersWithoutWaitingAgain() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let raw = expectation(description: "raw"), pending = expectation(description: "read waiting"), finished = expectation(description: "read deferred")
        let gates = LivePhotoNotificationGates(first: expectation(description: "first event"), second: expectation(description: "second event"))
        defer { gates.releaseFirst.signal(); gates.releaseSecond.signal() }
        let requester = ControlledCloudRequester(started: raw), lifecycle = LivePhotoKitLifecycle()
        let gateway = PhotoKitGateway(lifecycle: lifecycle,
            livePhotoRawReader: .init(requester: requester, storage: .init(root: root.appendingPathComponent("raw"))),
            livePhotoResourceIsCurrent: { _ in true }, diagnostics: { fields in
                if fields["phase"] == "live-photo-read", fields["event"] == "classification-pending" { pending.fulfill() }
                if fields["phase"] == "live-photo-stage", fields["stage"] == "classification", fields["result"] == "completed" { gates.injectSecond() }
            })
        gates.gateway = gateway
        let context = try await gateway.livePhotoLibraryContext()
        let task = Task { () -> Error? in
            defer { finished.fulfill() }
            do { _ = try await gateway.readLivePhotoResource(.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1"), purpose: .inventory, budget: .init()); return nil }
            catch { return error }
        }
        await fulfillment(of: [raw], timeout: 2)
        lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [])
        lifecycle.changeHook = { gates.classify() }
        gateway.recordLibraryChangeForTesting(); await fulfillment(of: [gates.first], timeout: 2)
        requester.finish(); await fulfillment(of: [pending], timeout: 2)
        gates.releaseFirst.signal()
        await fulfillment(of: [gates.second, finished], timeout: 2)
        gates.releaseSecond.signal()
        let error = await task.value; XCTAssertEqual(error as? LivePhotoReadDeferred, .classificationPending)
        _ = try await gateway.candidateSnapshot()
    }
    func testClassificationTimeoutRetainsButCancellationReleasesCompletedRawLease() async throws {
        for cancelled in [false, true] {
            let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let raw = expectation(description: "raw"), entered = expectation(description: "classification"), deadline = expectation(description: "deadline installed"), finished = expectation(description: "logical read finished")
            let release = DispatchSemaphore(value: 0); defer { release.signal() }
            let expiry = InventoryReadGate(), requester = ControlledCloudRequester(started: raw), lifecycle = LivePhotoKitLifecycle()
            lifecycle.initialAssets = [.init(identifier: "target", candidates: [cloudCandidate("target")])]
            let gateway = PhotoKitGateway(lifecycle: lifecycle,
                livePhotoRawReader: .init(requester: requester, storage: .init(root: root.appendingPathComponent("raw"))),
                livePhotoResourceIsCurrent: { _ in true }, classificationSleep: { duration in
                    XCTAssertEqual(duration, .seconds(5)); deadline.fulfill(); await expiry.hold()
                })
            let context = try await gateway.livePhotoLibraryContext(), budget = LivePhotoResourceBudget()
            let task = Task { () -> Result<Data, Error> in
                defer { finished.fulfill() }
                do {
                    let lease = try await gateway.readLivePhotoResource(.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1"), purpose: .inventory, budget: budget)
                    return .success(try Data(contentsOf: lease.url))
                } catch { return .failure(error) }
            }
            await fulfillment(of: [raw], timeout: 2)
            lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [])
            lifecycle.changeHook = { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
            gateway.recordLibraryChangeForTesting(); await fulfillment(of: [entered], timeout: 2)
            requester.finish(); await fulfillment(of: [deadline], timeout: 2)
            if cancelled { task.cancel() } else { await expiry.release() }
            await fulfillment(of: [finished], timeout: 2)
            release.signal(); await expiry.release()
            switch await task.value {
            case .success: XCTFail("Timed out/cancelled classification accepted bytes")
            case .failure(let error):
                if cancelled { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? LivePhotoReadDeferred, .classificationPending) }
            }
            _ = try await gateway.candidateSnapshot() // late marker cannot resume the completed waiter again
            if !cancelled {
                XCTAssertEqual(budget.reservedBytes, 3)
                await gateway.discardPendingLivePhotoReads()
            }
            let freed = await engineEventually { budget.reservedBytes == 0 }; XCTAssertTrue(freed)
        }
    }
    func testPendingClassificationPreventsNewPhysicalRead() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = LivePhotoKitLifecycle(), entered = expectation(description: "classification"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let requester = BufferedLivePhotoRequester(chunks: [Data([1])], fileExtension: nil)
        let gateway = PhotoKitGateway(lifecycle: lifecycle, livePhotoRawReader: .init(requester: requester, storage: .init(root: root.appendingPathComponent("raw"))), livePhotoResourceIsCurrent: { _ in true })
        let context = try await gateway.livePhotoLibraryContext()
        lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [])
        lifecycle.changeHook = { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        gateway.recordLibraryChangeForTesting(); await fulfillment(of: [entered], timeout: 2)
        do {
            _ = try await gateway.readLivePhotoResource(.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1"), purpose: .inventory, budget: .init())
            XCTFail("Read started with unclassified changes")
        } catch { XCTAssertEqual(error as? LivePhotoReadDeferred, .classificationPending) }
        XCTAssertTrue(requester.networkFlags.isEmpty)
        release.signal(); _ = try await gateway.candidateSnapshot()
    }
    func testCloudReadDiagnosticsBoundDetailAndAggregateBytesWithoutPrivateIDs() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let rows = LivePhotoDiagnosticRows(), diagnostics = IndexDiagnostics(sink: { rows.append($0) })
        let lifecycle = LivePhotoKitLifecycle(), gateway = PhotoKitGateway(lifecycle: lifecycle,
            livePhotoRawReader: .init(requester: BufferedLivePhotoRequester(chunks: [Data([1, 2, 3])], fileExtension: nil), storage: .init(root: root.appendingPathComponent("raw"))),
            livePhotoResourceIsCurrent: { _ in true }, indexDiagnostics: diagnostics)
        let context = try await gateway.livePhotoLibraryContext()
        for _ in 0..<10 {
            let lease = try await gateway.readLivePhotoResource(.photos(contextID: context.id, assetID: "private-asset", resourceKey: "private-name.HEIC", revision: "private-revision"), purpose: .inventory, budget: LivePhotoResourceBudget())
            XCTAssertEqual(try Data(contentsOf: lease.url), Data([1, 2, 3]))
        }
        diagnostics.flushObservations(force: true)
        let values = rows.values
        let summary = try XCTUnwrap(values.last { $0["phase"] == "live-photo-summary" })
        XCTAssertEqual(summary["raw-read.completed"], "10"); XCTAssertEqual(summary["raw-read.bytes"], "30")
        XCTAssertEqual(summary["resource-read.completed"], "10")
        XCTAssertEqual(summary["resource-read.writtenBytes"], "30")
        let resources = values.filter { $0["phase"] == "live-photo-resource" && $0["event"] == "terminal" }
        XCTAssertFalse(resources.isEmpty); XCTAssertLessThanOrEqual(resources.count, 2)
        XCTAssertTrue(resources.allSatisfy { $0["firstDataMS"] != nil && $0["completionGapMS"] != nil && $0["writeSumMS"] != nil })
        let details = values.filter { $0["phase"] == "live-photo-stage" && $0["stage"] == "raw-read" }
        XCTAssertFalse(details.isEmpty); XCTAssertLessThanOrEqual(details.count, 2)
        XCTAssertTrue(details.allSatisfy { $0["assetHandle"]?.hasPrefix("asset-") == true && $0["elapsedMS"] != nil })
        XCTAssertFalse(String(describing: values).contains("private-"))
    }
    func testCompletionDiagnosticsDistinguishProgressFromNormalNoProgressReturn() async throws {
        let rows = LivePhotoDiagnosticRows(), diagnostics = IndexDiagnostics(sink: { rows.append($0) })
        _ = try await diagnostics.measureLivePhoto(.completion) { false }
        _ = try await diagnostics.measureLivePhoto(.completion) { true }
        diagnostics.flushObservations(force: true)
        let summary = try XCTUnwrap(rows.values.last { $0["phase"] == "live-photo-summary" })
        XCTAssertEqual(summary["completion.no-progress"], "1")
        XCTAssertEqual(summary["completion.advanced"], "1")
        XCTAssertNil(summary["completion.completed"])
    }
    func testRawCompletionDuringClassificationWaitsWithoutDiscardingUnrelatedBytes() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "raw request"), classifying = expectation(description: "classification entered")
        let readReachedFence = expectation(description: "read reached pending fence")
        readReachedFence.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0); defer { release.signal() }
        let requester = ControlledCloudRequester(started: started), lifecycle = LivePhotoKitLifecycle()
        lifecycle.initialAssets = [.init(identifier: "target", candidates: [cloudCandidate("target")])]
        let gateway = PhotoKitGateway(lifecycle: lifecycle,
            livePhotoRawReader: .init(requester: requester, storage: .init(root: root.appendingPathComponent("raw"))),
            livePhotoResourceIsCurrent: { _ in true }, diagnostics: { fields in
                if fields["phase"] == "live-photo-read", fields["event"] == "classification-pending" { readReachedFence.fulfill() }
            })
        _ = try await gateway.candidateSnapshot()
        let context = try await gateway.livePhotoLibraryContext(), budget = LivePhotoResourceBudget()
        let task = Task {
            do {
                let lease = try await gateway.readLivePhotoResource(.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1"), purpose: .inventory, budget: budget)
                return try Data(contentsOf: lease.url)
            } catch { readReachedFence.fulfill(); throw error }
        }
        await fulfillment(of: [started], timeout: 2)
        lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [.init(identifier: "other", candidates: [cloudCandidate("other")])], changedAssets: [])
        lifecycle.changeHook = { classifying.fulfill(); _ = release.wait(timeout: .now() + 5) }
        gateway.recordLibraryChangeForTesting()
        await fulfillment(of: [classifying], timeout: 2)
        requester.finish()
        await fulfillment(of: [readReachedFence], timeout: 2)
        release.signal()
        let data = try await task.value
        XCTAssertEqual(data, Data([1, 2, 3]))
        let freed = await engineEventually { budget.reservedBytes == 0 }; XCTAssertTrue(freed)
    }
    func testUnknownCoverageWhileInspectingCannotSaveIdentityObservation() async throws {
        let f = try await inventoryFixture(count: 1); defer { try? FileManager.default.removeItem(at: f.root) }
        let started = expectation(description: "raw read"), requester = ControlledCloudRequester(started: started)
        let lifecycle = LivePhotoKitLifecycle()
        lifecycle.initialAssets = [.init(identifier: "asset-0", candidates: [cloudCandidate("asset-0")])]
        let gateway = PhotoKitGateway(lifecycle: lifecycle, livePhotoRawReader: .init(requester: requester, storage: .init(root: f.root.appendingPathComponent("raw"))), livePhotoResourceIsCurrent: { _ in true })
        try await gateway.restoreInventoryContext(f.photos.context); _ = try await gateway.candidateSnapshot()
        await f.photos.useNativeRead { ref, purpose, budget in try await gateway.readLivePhotoResource(ref, purpose: purpose, budget: budget) }
        let c = LivePhotoInventoryCoordinator(store: f.store, photos: f.photos, metadata: MutatingInventoryMetadata {
            gateway.invalidateObservationContinuity(); _ = try await gateway.candidateSnapshot()
        })
        try await c.resumeInitialInventory()
        let task = Task { try await c.processNextInventoryItem(now: Date()) }
        await fulfillment(of: [started], timeout: 2); requester.finish()
        do { _ = try await task.value; XCTFail("Unknown coverage accepted during metadata inspection") } catch { }
        let summary = try await c.summary(); XCTAssertEqual(summary.identified, 0); XCTAssertEqual(summary.pending, 1)
    }
    func testCloudResourceReadAcceptsUnrelatedChangesAndRejectsInvalidation() async throws {
        for mode in ["unrelated", "neutral-target", "revision-neutral", "target", "deleted", "unknown", "revision", "permission"] {
            let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let started = expectation(description: "read " + mode)
            let requester = ControlledCloudRequester(started: started)
            let lifecycle = LivePhotoKitLifecycle(), validity = CloudResourceValidity()
            lifecycle.initialAssets = [.init(identifier: "target", candidates: [cloudCandidate("target")])]
            let reader = LivePhotoRawResourceReader(requester: requester, storage: .init(root: root.appendingPathComponent("raw")))
            let gateway = PhotoKitGateway(lifecycle: lifecycle, livePhotoRawReader: reader, livePhotoResourceIsCurrent: { _ in validity.current })
            _ = try await gateway.candidateSnapshot()
            let context = try await gateway.livePhotoLibraryContext()
            let ref = LivePhotoResourceRef.photos(contextID: context.id, assetID: "target", resourceKey: "original", revision: "r1")
            let budget = LivePhotoResourceBudget()
            let task = Task {
                let lease = try await gateway.readLivePhotoResource(ref, purpose: .inventory, budget: budget)
                return try Data(contentsOf: lease.url)
            }
            await fulfillment(of: [started], timeout: 2)
            if mode == "permission" { lifecycle.access = .denied }
            else if mode == "revision" { validity.invalidate() }
            else {
                if mode == "unrelated" { lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [.init(identifier: "other", candidates: [cloudCandidate("other")])], changedAssets: []) }
                if mode == "target" { lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [.init(identifier: "target", candidates: [cloudCandidate("target")])]) }
                if mode == "neutral-target" || mode == "revision-neutral" {
                    lifecycle.nextChange = .incremental(removedAssetIDs: [], insertedAssets: [], changedAssets: [.init(identifier: "target", candidates: [cloudCandidate("target")], inputUnchanged: true)])
                    if mode == "revision-neutral" { validity.invalidate() }
                }
                if mode == "deleted" { lifecycle.nextChange = .incremental(removedAssetIDs: ["target"], insertedAssets: [], changedAssets: []) }
                gateway.recordLibraryChangeForTesting()
                _ = try await gateway.candidateSnapshot()
            }
            requester.finish()
            if mode == "unrelated" || mode == "neutral-target" {
                let bytes = try await task.value
                XCTAssertEqual(bytes, Data([1,2,3]))
            } else {
                do { _ = try await task.value; XCTFail("Accepted " + mode) } catch { }
            }
            let released = await engineEventually { budget.reservedBytes == 0 }; XCTAssertTrue(released, mode)
        }
    }
    func testGuardedOrdinaryCallDefersBehindRecoveredPairedBlock() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.gateway.setLivePhotoRecoveryBlocks([UUID()])
        do {
            _ = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in XCTFail("Existing unknown block") })
            XCTFail("Expected no-submission deferral")
        } catch is PhotosAdmissionDeferred { }
        catch { XCTFail("An earlier mutation's uncertainty cannot belong to this call: \(error)") }
        XCTAssertTrue(f.lifecycle.commands.isEmpty)
        await f.gateway.setLivePhotoRecoveryBlocks([])
        let saved = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in })
        XCTAssertEqual(saved, "created")
    }
    func testOrdinaryEngineDefersBehindUnknownPairedResultWithoutPhantomAttempt() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let source = f.root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try makeLivePhotoImage(at: source.appendingPathComponent("ordinary.jpg"), identifier: nil)
        let store = try SyncStore(url: f.root.appendingPathComponent("engine.sqlite"))
        let sourceID = try await store.registerSource(url: source)
        f.gateway.attachIndexStore(store)
        f.lifecycle.failure = PhotoKitGatewayError.resultUnknown("paired result lost")
        do { _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in }); XCTFail("Expected unknown") } catch { }
        f.lifecycle.failure = nil
        let engine = SyncEngine(store: store, photos: f.gateway, livePhotoDirectoryObserver: DirectoryObserverProbe(store: store))
        await engine.scanEnabledSources()
        let first = try await store.activeSourceSummary()
        XCTAssertEqual(first.pending, 1); XCTAssertEqual(first.importing, 0)
        await f.gateway.setLivePhotoRecoveryBlocks([])
        await engine.scan(sourceIDs: [sourceID])
        let final = try await store.activeSourceSummary()
        XCTAssertEqual(final.imported, 1); XCTAssertEqual(final.importing, 0)
        XCTAssertEqual(f.lifecycle.commands.count, 2, "Only original unknown pair and later confirmed ordinary request")
    }
    func testFinalGuardFilesystemFailureHasDefiniteNoSubmissionEvidence() async throws {
        for retirement in [false, true] {
            let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
            let absent = f.root.appendingPathComponent("removed-before-final-guard")
            let guardRead: @Sendable () throws -> Bool = {
                _ = try FileManager.default.attributesOfItem(atPath: absent.path)
                return true
            }
            do {
                if retirement {
                    try await f.gateway.retireLivePhotoComponents(assetIDs: ["old"], expectedGeneration: f.generation, beforeMutation: guardRead)
                } else {
                    _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation,
                        beforeMutation: guardRead, onPlaceholder: { _ in XCTFail("No asset request before admission") })
                }
                XCTFail("Missing guard read accepted")
            } catch let error as PhotoKitGatewayError {
                XCTAssertEqual(error.recoveryEvidence, .definitelyNotCommitted)
            } catch { XCTFail("Affirmative prevention lost: \(error)") }
            XCTAssertTrue(f.lifecycle.commands.isEmpty)
            let saved = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, onPlaceholder: { _ in })
            XCTAssertEqual(saved, "created", "A prevented request cannot poison unrelated Photos writes")
        }
    }
    func testRestoredCatalogProducerUsesSavedContextBeforeFirstFetch() async throws {
        let f = try await makeLivePhotoStoreFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let lifecycle = LivePhotoKitLifecycle(); lifecycle.emitInventoryOnLoad = true
        let gateway = PhotoKitGateway(lifecycle: lifecycle); gateway.attachIndexStore(f.store)
        try await gateway.restoreInventoryContext(f.context)
        _ = try await gateway.candidateSnapshot()
        let descriptor = try await f.store.livePhotoAssetDescriptor(context: f.context, assetID: "new-on-start")
        XCTAssertNotNil(descriptor, "First metadata fetch must not enqueue under a provisional context")
    }
    func testUnverifiedLibraryIdentityPreventsPairedMutation() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let context = try await f.gateway.livePhotoLibraryContext()
        f.lifecycle.missingIDs = ["old-anchor"]
        let verified = try await f.gateway.verifyLivePhotoContext(context: context, anchorAssetIDs: ["old-anchor"], allowUnanchored: false)
        XCTAssertFalse(verified)
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in XCTFail("Unknown library") })
            XCTFail("Unknown library accepted mutation")
        } catch is PhotosAdmissionDeferred { }
        XCTAssertEqual(f.lifecycle.commands.count, 0)
    }
    func testOrdinaryUnknownBlocksPairedCreationWithoutInventingSecondUnknown() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        f.lifecycle.failure = PhotoKitGatewayError.resultUnknown("ordinary callback lost")
        do { _ = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, onPlaceholder: { _ in }); XCTFail("Expected unknown") } catch { }
        f.lifecycle.failure = nil
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in XCTFail("No second request") })
            XCTFail("Ordinary unknown bypassed")
        } catch is PhotosAdmissionDeferred { }
        XCTAssertEqual(f.lifecycle.commands.count, 1)
    }
    func testDurableOrdinaryAttemptBlocksPairedMutationAtLastGuard() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let db = try await makeLivePhotoStoreFixture(); defer { try? FileManager.default.removeItem(at: db.root) }
        try await db.store.beginAttempt(fileID: db.first, attemptID: UUID())
        f.gateway.attachIndexStore(db.store)
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in XCTFail("Durable ordinary attempt bypassed") })
            XCTFail("Expected admission deferral")
        } catch is PhotosAdmissionDeferred { }
        XCTAssertEqual(f.lifecycle.commands.count, 0)
    }
    func testDurableUnknownGroupBlocksOrdinaryWithoutRecoveryCallback() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let stored = try await makeLivePhotoStoreFixture(); defer { try? FileManager.default.removeItem(at: stored.root) }
        let op = livePhotoOperation(context: stored.context, photoID: stored.first, motionID: stored.second)
        _ = try await stored.store.reserveLivePhotoOperation(op)
        try await stored.store.beginLivePhotoCreation(operationID: op.id)
        f.gateway.attachIndexStore(stored.store)
        do {
            _ = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in })
            XCTFail("Durable submitted group bypassed after missing success callback")
        } catch { }
        XCTAssertEqual(f.lifecycle.commands.count, 0)
    }

    func testOneRequestContainsOriginalPhotoAndPairedVideo() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let result = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, photoFilename: "original.heic", motionFilename: "original.mov",
            preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in })
        XCTAssertEqual(result, "created")
        let command = try XCTUnwrap(f.lifecycle.commands.first)
        XCTAssertEqual(command.resources.map(\.type), [.photo, .pairedVideo])
        XCTAssertEqual(command.resources.map(\.shouldMoveFile), [false, false])
        XCTAssertEqual(command.resources.map(\.originalFilename), ["original.heic", "original.mov"])
    }

    func testCleanupOnlySubmitsFrozenAssetIDs() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.gateway.retireLivePhotoComponents(assetIDs: ["old-photo", "old-motion"], expectedGeneration: f.generation, beforeMutation: { true })
        guard case .retireComponents(let ids) = f.lifecycle.commands.first else { return XCTFail("Expected retirement command") }
        XCTAssertEqual(ids, ["old-photo", "old-motion"])
    }

    func testOrdinaryAndLivePhotoSharePhysicalMutationSlot() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let entered = expectation(description: "first physical request"), gate = DirectoryTestGate()
        f.lifecycle.entered = entered; f.lifecycle.gate = gate
        let first = Task { try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, onPlaceholder: { _ in }) }
        await fulfillment(of: [entered], timeout: 5)
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in })
            XCTFail("Concurrent mutation admitted")
        } catch is PhotosAdmissionDeferred { }
        await gate.release(); _ = try await first.value
        XCTAssertEqual(f.lifecycle.maximumActive, 1); XCTAssertEqual(f.lifecycle.commands.count, 1)
    }

    func testUnknownRetirementBlocksOrdinaryCreation() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        f.lifecycle.failure = PhotoKitGatewayError.resultUnknown("unknown deletion")
        do { try await f.gateway.retireLivePhotoComponents(assetIDs: ["old"], expectedGeneration: f.generation, beforeMutation: { true }); XCTFail("Expected unknown") }
        catch let error as PhotoKitGatewayError { XCTAssertEqual(error.recoveryEvidence, .unknown) }
        f.lifecycle.failure = nil
        do { _ = try await f.gateway.create(fileURL: f.photo, kind: .image, expectedGeneration: f.generation, onPlaceholder: { _ in }); XCTFail("Unknown deletion bypassed") }
        catch is PhotosAdmissionDeferred { }
        XCTAssertEqual(f.lifecycle.commands.count, 1)
    }

    func testFinalGuardRejectsWithoutCreatingAssetRequest() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { false }, onPlaceholder: { _ in XCTFail("Checkpoint before admission") })
            XCTFail("Expected no-mutation deferral")
        } catch is PhotosAdmissionDeferred { }
        XCTAssertTrue(f.lifecycle.commands.isEmpty)
    }

    func testCheckpointFailureRemainsUnknownAndBlocksOtherMutations() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            _ = try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in throw CocoaError(.fileWriteOutOfSpace) })
            XCTFail("Checkpoint failure lost")
        } catch let error as PhotoKitGatewayError { XCTAssertEqual(error.recoveryEvidence, .unknown) }
        do { try await f.gateway.retireLivePhotoComponents(assetIDs: ["old"], expectedGeneration: f.generation, beforeMutation: { true }); XCTFail("Checkpoint block bypassed") } catch { }
        XCTAssertEqual(f.lifecycle.commands.count, 1)
    }

    func testLateConfirmedCallbackWinsOverCallerCancellation() async throws {
        let f = try await contractFixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let entered = expectation(description: "submitted"), gate = DirectoryTestGate()
        f.lifecycle.entered = entered; f.lifecycle.gate = gate
        let work = Task { try await f.gateway.createLivePhoto(photoURL: f.photo, motionURL: f.motion, preservation: knownLivePhotoSnapshot(), expectedGeneration: f.generation, beforeMutation: { true }, onPlaceholder: { _ in }) }
        await fulfillment(of: [entered], timeout: 5)
        work.cancel(); await gate.release()
        let identifier = try await work.value; XCTAssertEqual(identifier, "created")
    }

    private func contractFixture() async throws -> (root: URL, photo: URL, motion: URL, gateway: PhotoKitGateway, lifecycle: LivePhotoKitLifecycle, generation: Int) {
        let root = try temporaryDirectory(), photo = root.appendingPathComponent("photo.jpg"), motion = root.appendingPathComponent("motion.mov")
        try Data([1]).write(to: photo); try Data([2]).write(to: motion)
        let lifecycle = LivePhotoKitLifecycle(), gateway = PhotoKitGateway(lifecycle: lifecycle)
        let snapshot = try await gateway.candidateSnapshot()
        return (root, photo, motion, gateway, lifecycle, snapshot.generation)
    }
}

private actor OwnImportWorkerProbe {
    var done = false
    func finish() { done = true }
}

private final class LivePhotoDiagnosticRows: @unchecked Sendable {
    private let lock = NSLock()
    private var rows = [[String: String]]()
    var values: [[String: String]] { lock.lock(); defer { lock.unlock() }; return rows }
    func append(_ fields: [String: String]) { lock.lock(); rows.append(fields); lock.unlock() }
}

private final class RetainedReadCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.lock(); armed = true; lock.unlock() }
    func check() {
        lock.lock(); let shouldCancel = armed; lock.unlock()
        if shouldCancel { withUnsafeCurrentTask { $0?.cancel() } }
    }
}
private final class LivePhotoNotificationGates: @unchecked Sendable {
    let first: XCTestExpectation, second: XCTestExpectation
    let releaseFirst = DispatchSemaphore(value: 0), releaseSecond = DispatchSemaphore(value: 0)
    weak var gateway: PhotoKitGateway?
    private let lock = NSLock()
    private var count = 0, injected = false
    init(first: XCTestExpectation, second: XCTestExpectation) { self.first = first; self.second = second }
    func classify() {
        lock.lock(); count += 1; let initial = count == 1; lock.unlock()
        (initial ? first : second).fulfill()
        _ = (initial ? releaseFirst : releaseSecond).wait(timeout: .now() + 5)
    }
    func injectSecond() {
        lock.lock(); let shouldInject = !injected; injected = true; lock.unlock()
        if shouldInject { gateway?.recordLibraryChangeForTesting() }
    }
}

final class LivePhotoKitLifecycle: PhotoKitLifecycle, @unchecked Sendable {
    let lock = NSLock()
    private(set) var commands = [PhotoKitCreateCommand]()
    private var active = 0
    private(set) var maximumActive = 0
    var entered: XCTestExpectation?
    var gate: DirectoryTestGate?
    var failure: Error?
    var failureAfterPlaceholder: Error?
    var access: PhotoKitAccess = .authorized
    var initialAssets: [PhotoKitCandidateAsset] = []
    var nextChange: PhotoKitCandidateIndexChange = .reload
    var changeHook: (@Sendable () -> Void)?
    func currentAccess() -> PhotoKitAccess { access }
    func requestReadWriteAuthorization() async -> PhotoKitAccess { .authorized }
    func isAvailable() -> Bool { true }
    var emitInventoryOnLoad = false
    var inventoryAttachment: (SyncStore, @Sendable () -> LibraryContext)?
    var missingIDs = Set<String>()
    func attachLivePhotoInventory(store: SyncStore, context: @escaping @Sendable () -> LibraryContext) { inventoryAttachment = (store, context) }
    func loadCandidateAssets() throws -> [PhotoKitCandidateAsset] {
        if emitInventoryOnLoad, let attachment = inventoryAttachment {
            let context = attachment.1()
            try attachment.0.enqueueLivePhotoCatalogAssets(context: context, assets: [livePhotoAsset(context: context, id: "new-on-start")])
        }
        return initialAssets
    }
    func candidateIndexChange(for change: PHChange?) throws -> PhotoKitCandidateIndexChange { changeHook?(); return nextChange }
    func fetch(identifier: String) throws -> Bool { !missingIDs.contains(identifier) }
    func submit(_ command: PhotoKitCreateCommand, beforeMutation: @escaping @Sendable () -> Bool, onPlaceholder: @escaping @Sendable (String) throws -> Void) async throws -> PhotoKitSubmissionResult {
        guard beforeMutation() else { return .preventedBeforeMutation }
        lock.lock(); commands.append(command); active += 1; maximumActive = max(maximumActive, active); lock.unlock()
        defer { lock.lock(); active -= 1; lock.unlock() }
        entered?.fulfill(); entered = nil
        if let gate { await gate.wait() }
        if let failure { throw failure }
        if case .retireComponents = command { return .retired }
        do { try onPlaceholder("created") } catch { return .checkpointFailed }
        if let failureAfterPlaceholder { throw failureAfterPlaceholder }
        return .committed(identifier: "created")
    }
}

private final class CloudResourceValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    var current: Bool { lock.lock(); defer { lock.unlock() }; return valid }
    func invalidate() { lock.lock(); valid = false; lock.unlock() }
}

private func cloudCandidate(_ key: String) -> MatchCandidate {
    MatchCandidate(key: key, metadata: MediaMetadata(filename: "fixture.jpg", kind: .image, captureSecond: nil, rawCaptureTime: nil, make: nil, model: nil, width: nil, height: nil, duration: nil))
}
