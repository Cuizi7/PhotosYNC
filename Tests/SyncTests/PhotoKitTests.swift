import Photos
import XCTest

final class PhotoKitTests: XCTestCase {
    func testPhotosQueryOmitsOnlySharedAlbumCopies() {
        let query = PhotoKitLibrary().fetchOptions
        XCTAssertFalse(query.includeAssetSourceTypes.contains(.typeCloudShared))
        XCTAssertTrue(query.includeAssetSourceTypes.contains(.typeUserLibrary))
        XCTAssertTrue(query.includeAssetSourceTypes.contains(.typeiTunesSynced))
        XCTAssertTrue(query.includeHiddenAssets)
        XCTAssertTrue(query.includeAllBurstAssets)
    }

    func testSpaceLimitDistinguishesAnotherDownloadFromOversize() throws {
        let space = TemporarySpace(limit: 8)
        let first = try Download(name: "first.jpg", space: space)
        let other = try Download(name: "second.jpg", space: space)
        try first.receive(Data(count: 6))
        XCTAssertThrowsError(try other.receive(Data(count: 3))) {
            XCTAssertEqual($0 as? MediaError, .spaceBusy)
        }
        XCTAssertThrowsError(try other.finish(nil))
        XCTAssertThrowsError(try first.receive(Data(count: 3))) {
            XCTAssertEqual($0 as? MediaError, .originalTooLarge)
        }
        XCTAssertThrowsError(try first.finish(nil))
        try space.reserve(8)
    }

    func testRemoteImageAndPhotosDownloadShareSpaceAndReleaseIt() throws {
        let disk = try FixtureDirectory()
        let url = try disk.put("a/image.jpg")
        let file = try SourceFile(folder: SourceFolder(url.deletingLastPathComponent()), url: url, kind: .photo)
        let size = try Data(contentsOf: url).count
        let space = TemporarySpace(limit: size)
        let download = try Download(name: "part.jpg", space: space)
        try download.receive(Data([0]))
        XCTAssertThrowsError(try SourceReads.copyImage(file, space: space) {}) {
            XCTAssertEqual($0 as? MediaError, .spaceBusy)
        }
        download.cancel()
        XCTAssertThrowsError(try download.finish(nil))
        var local: Resource? = try SourceReads.copyImage(file, space: space) {}
        let copy = try XCTUnwrap(local?.url)
        XCTAssertThrowsError(try space.reserve(1))
        local = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try space.reserve(size)
        let large = try SourceReads.copyImage(file, space: TemporarySpace(limit: size - 1)) {}
        XCTAssertEqual(try Data(contentsOf: large.url), try Data(contentsOf: url))
    }

    func testAnUnfinishedCopyOnlyHoldsTheBytesAlreadyReceived() throws {
        let disk = try FixtureDirectory()
        let url = try disk.put("a/image.jpg")
        let capacity = 3 << 20
        try Data(count: capacity).write(to: url)
        let file = try SourceFile(folder: SourceFolder(url.deletingLastPathComponent()), url: url, kind: .photo)
        let space = TemporarySpace(limit: capacity)
        var checked = false
        let local = try SourceReads.copyImage(file, space: space) {
            if !checked {
                do { try space.reserve(1); space.release(1) }
                catch { XCTFail("An unfinished copy reserved space for bytes it had not read") }
                checked = true
            }
        }
        XCTAssertTrue(checked)
        XCTAssertEqual(try Data(contentsOf: local.url).count, capacity)
    }

    func testResourceRoles() throws {
        let roles: [PHAssetResourceType] = [.photo, .adjustmentData, .fullSizePhoto, .pairedVideo]
        for order in [roles, Array(roles.reversed())] {
            for (part, expected) in [(Part.original, PHAssetResourceType.photo), (.edit, .fullSizePhoto), (.motion, .pairedVideo)] {
                let selected = try XCTUnwrap(PhotoKitLibrary.select(part, for: .photo, in: order))
                XCTAssertEqual(order[selected], expected)
            }
        }
        XCTAssertNil(PhotoKitLibrary.select(.original, for: .photo, in: [.photo, .photo]))
        XCTAssertNil(PhotoKitLibrary.select(.edit, for: .photo, in: [.photo]))
        XCTAssertNil(PhotoKitLibrary.select(.motion, for: .video, in: roles))
        XCTAssertFalse(PhotoKitLibrary.options("name.mov").shouldMoveFile)
        XCTAssertEqual(PhotoKitLibrary.options("name.mov").originalFilename, "name.mov")
        let pair = Import(files: [], photo: Resource(Fixtures.original("paired.jpg")),
                          video: Resource(Fixtures.original("paired.mov")))
        XCTAssertEqual(PhotoKitLibrary.roles(pair).map(\.0), [.photo, .pairedVideo])
    }

    func testEditedMotionHasItsOwnUniqueRole() {
        let roles: [PHAssetResourceType] = [.pairedVideo, .fullSizePairedVideo, .photo, .fullSizePhoto]
        XCTAssertEqual(PhotoKitLibrary.select(.editMotion, for: .photo, in: roles), 1)
        XCTAssertNil(PhotoKitLibrary.select(.editMotion, for: .photo, in: [.pairedVideo]))
        XCTAssertNil(PhotoKitLibrary.select(.editMotion, for: .video, in: roles))
        XCTAssertNil(PhotoKitLibrary.select(.editMotion, for: .photo, in: roles + [.fullSizePairedVideo]))
        XCTAssertEqual(PhotoKitLibrary.knownSizes(for: .photo, roles: roles) { $0 == 1 ? 123 : nil }, [.editMotion: 123])
    }

    func testResourceSizesRequireUniqueRolesAndKnownBytes() {
        let roles: [PHAssetResourceType] = [.fullSizePhoto, .photo, .adjustmentData, .pairedVideo, .pairedVideo]
        let sizes: [Int?] = [nil, 21, 32, 43, 54]
        XCTAssertEqual(PhotoKitLibrary.knownSizes(for: .photo, roles: roles) { sizes[$0] }, [.original: 21])
        XCTAssertEqual(PhotoKitLibrary.knownSizes(for: .photo, roles: [.photo, .pairedVideo]) { _ in 9 },
                       [.original: 9, .motion: 9])
        XCTAssertEqual(PhotoKitLibrary.knownSizes(for: .video, roles: [.fullSizeVideo, .video]) { $0 == 0 ? 18 : 0 },
                       [.edit: 18, .original: 0])
    }

    func testExactContentReadsEveryChunkEvenWithNoTemporarySpace() async throws {
        let space = TemporarySpace.shared
        try space.reserve(space.limit)
        defer { space.release(space.limit) }

        let request = PhotoResourceRequest { receive, complete in
            receive(Data("a".utf8))
            receive(Data("bc".utf8))
            complete(nil)
            return {}
        }
        let id = try await request.contentID()
        XCTAssertEqual(id.byteCount, 3)
        XCTAssertEqual(id.digest.map { String(format: "%02x", $0) }.joined(),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testExactContentRequiresASuccessfulTerminalCallback() async throws {
        let injected = PHPhotosError(.operationInterrupted)
        let request = PhotoResourceRequest { receive, complete in
            receive(Data([1, 2, 3]))
            complete(injected)
            return {}
        }
        do {
            _ = try await request.contentID()
            XCTFail("A failed request cannot establish exact content")
        } catch let error as PHPhotosError {
            XCTAssertEqual(error.code, injected.code)
        }
    }

    func testExactContentCancellationCancelsThePhotoKitRequest() async throws {
        let started = expectation(description: "request entered")
        let cancelled = expectation(description: "PhotoKit request cancelled")
        let request = PhotoResourceRequest { receive, complete in
            receive(Data([1, 2, 3]))
            started.fulfill()
            return {
                cancelled.fulfill()
                complete(nil)
            }
        }
        let reading = Task { try await request.contentID() }
        defer { reading.cancel() }
        await fulfillment(of: [started], timeout: 3)
        reading.cancel()
        do {
            _ = try await reading.value
            XCTFail("Cancelled requests cannot establish exact content")
        } catch is CancellationError {}
        await fulfillment(of: [cancelled], timeout: 3)
    }

    func testFailedChunkReportsQuotaErrorWhenPhysicalCompletionFollows() async throws {
        let space = TemporarySpace(limit: 6)
        let download = try Download(name: "staged.mov", space: space)
        let request = PhotoResourceRequest { receive, complete in
            receive(Data(count: 4))
            receive(Data(count: 3))
            receive(Data(count: 1))
            complete(nil)
            return {}
        }
        do {
            _ = try await request.read(receive: download.receive, finish: download.finish, abandon: download.cancel)
            XCTFail("The staged resource must fit in its temporary quota")
        } catch let error as MediaError {
            XCTAssertEqual(error, .originalTooLarge)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.url.path))
        try space.reserve(space.limit)
        space.release(space.limit)
    }

    func testPhysicalCompletion() throws {
        let space = TemporarySpace(limit: 8)
        let original = try Download(name: "one.jpg", space: space)
        try original.receive(Data([1, 2, 3]))
        original.cancel()
        XCTAssertThrowsError(try space.reserve(6)) { XCTAssertEqual($0 as? MediaError, .spaceBusy) }
        XCTAssertThrowsError(try original.finish(nil)) { XCTAssertTrue($0 is CancellationError) }
        let second = try Download(name: "two.jpg", space: space)
        try second.receive(Data(repeating: 0xAA, count: 7))
        var held: Resource? = try second.finish(nil)
        let third = try Download(name: "three.mov", space: space)
        XCTAssertThrowsError(try third.receive(Data([1, 2])))
        XCTAssertThrowsError(try third.finish(nil))
        let url = try XCTUnwrap(held?.url)
        XCTAssertEqual(try Data(contentsOf: url), Data(repeating: 0xAA, count: 7))
        held = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try space.reserve(8)
    }

    func testTemporaryOriginalsShareTwoGiBAndReturnSpace() throws {
        let space = TemporarySpace()
        let gib = 1 << 30
        try space.reserve(gib)
        try space.reserve(gib)
        XCTAssertThrowsError(try space.reserve(1))
        space.release(gib)
        try space.reserve(gib)
        space.release(2 * gib)
        try space.reserve(2 * gib)
    }

    func testFinalAdmission() throws {
        let old = Asset(id: "old", name: "x.mov", kind: .video, revision: "a")
        let live = Asset(id: "live", name: "p.heic", kind: .photo, revision: "b", live: true)
        XCTAssertTrue(PhotoKitLibrary.safe(old, roles: [.video], shared: false))
        XCTAssertFalse(PhotoKitLibrary.safe(old, roles: [.video], shared: true))
        XCTAssertFalse(PhotoKitLibrary.safe(live, roles: [.photo], shared: false))
        XCTAssertTrue(PhotoKitLibrary.safe(live, roles: [.photo, .pairedVideo], shared: false))
        XCTAssertFalse(PhotoKitLibrary.safe(live, roles: [.photo, .pairedVideo], shared: true))
        XCTAssertFalse(PhotoKitLibrary.safe(live, roles: [.photo, .pairedVideo, .adjustmentData], shared: false))
        XCTAssertFalse(PhotoKitLibrary.safe(old, roles: [.video, .adjustmentData], shared: false))
        var dual = Asset(id: "dual", name: "d", kind: .photo, revision: "1")
        XCTAssertFalse(PhotoKitLibrary.safe(dual, roles: [.photo, .pairedVideo], shared: false))
        dual.extraMotion = true
        XCTAssertTrue(PhotoKitLibrary.safe(dual, roles: [.photo, .pairedVideo], shared: false))
        let edited = Asset(id: "edited", name: "photo.jpg", kind: .photo, revision: "1", edited: true)
        let roles: [PHAssetResourceType] = [.photo, .adjustmentData, .fullSizePhoto]
        XCTAssertFalse(PhotoKitLibrary.safe(edited, roles: roles, shared: false))
        XCTAssertTrue(PhotoKitLibrary.safe(edited, roles: roles, shared: false, allowingEdits: true))
        XCTAssertFalse(PhotoKitLibrary.safe(edited, roles: roles, shared: true, allowingEdits: true))
        XCTAssertFalse(PhotoKitLibrary.safe(edited, roles: roles + [.alternatePhoto], shared: false, allowingEdits: true))
        let pending = PhotoKitLibrary.failure(PHPhotosError(.operationInterrupted))
        XCTAssertEqual(pending, .unknown)
        for code: PHPhotosError.Code in [.userCancelled, .accessRestricted, .accessUserDenied, .invalidResource,
                                          .missingResource, .changeNotSupported, .requestNotSupportedForAsset, .notEnoughSpace] {
            guard case .rejected = PhotoKitLibrary.failure(PHPhotosError(code)) else {
                return XCTFail("explicit rejection should be distinguished from a lost callback")
            }
        }
    }
}
