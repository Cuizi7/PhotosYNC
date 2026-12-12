import Photos
import XCTest

final class PhotoKitTests: XCTestCase {
    func testResourceRoles() throws {
        let roles: [PHAssetResourceType] = [.photo, .adjustmentData, .fullSizePhoto, .pairedVideo]
        XCTAssertEqual(PhotoKitLibrary.select(.original, for: .photo, in: roles), 0)
        XCTAssertEqual(PhotoKitLibrary.select(.edit, for: .photo, in: roles), 2)
        XCTAssertEqual(PhotoKitLibrary.select(.motion, for: .photo, in: roles), 3)
        XCTAssertNil(PhotoKitLibrary.select(.original, for: .photo, in: [.photo, .photo]))
        XCTAssertNil(PhotoKitLibrary.select(.edit, for: .photo, in: [.photo]))
        XCTAssertNil(PhotoKitLibrary.select(.motion, for: .video, in: roles))
        XCTAssertFalse(PhotoKitLibrary.options("name.mov").shouldMoveFile)
        XCTAssertEqual(PhotoKitLibrary.options("name.mov").originalFilename, "name.mov")
        let pair = Import(files: [], photo: Resource(Fixtures.original("paired.jpg")),
                          video: Resource(Fixtures.original("paired.mov")))
        XCTAssertEqual(PhotoKitLibrary.roles(pair).map(\.0), [.photo, .pairedVideo])
    }

    func testPhysicalCompletion() throws {
        let space = TemporarySpace(limit: 8)
        let original = try Download(name: "one.jpg", space: space)
        try original.receive(Data([1, 2, 3]))
        let url = original.url
        original.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(space.used, 3)
        XCTAssertThrowsError(try original.finish(nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(space.used, 0)
        let second = try Download(name: "two.jpg", space: space)
        try second.receive(Data(repeating: 0xAA, count: 7))
        var held: Resource? = try second.finish(nil)
        let third = try Download(name: "three.mov", space: space)
        XCTAssertThrowsError(try third.receive(Data([1, 2])))
        XCTAssertThrowsError(try third.finish(nil))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(held?.url)).count, 7)
        held = nil
        XCTAssertEqual(space.used, 0)
    }

    func testTemporaryOriginalsShareTwoGiBAndReturnSpace() throws {
        let space = TemporarySpace()
        let gib = 1 << 30
        try space.reserve(gib)
        try space.reserve(gib)
        XCTAssertThrowsError(try space.reserve(1))
        XCTAssertEqual(space.used, 2 * gib)
        space.release(gib)
        try space.reserve(gib)
        space.release(2 * gib)
        XCTAssertEqual(space.used, 0)
    }

    func testFinalAdmission() throws {
        let old = Asset(id: "old", name: "x.mov", kind: .video, revision: "a")
        let live = Asset(id: "live", name: "p.heic", kind: .photo, revision: "b", live: true)
        XCTAssertTrue(PhotoKitLibrary.safe(old, roles: [.video], shared: false))
        XCTAssertFalse(PhotoKitLibrary.safe(old, roles: [.video], shared: true))
        XCTAssertFalse(PhotoKitLibrary.safe(live, roles: [.photo], shared: false))
        XCTAssertFalse(PhotoKitLibrary.safe(old, roles: [.video, .adjustmentData], shared: false))
        var dual = Asset(id: "dual", name: "d", kind: .photo, revision: "1")
        XCTAssertFalse(PhotoKitLibrary.safe(dual, roles: [.photo, .pairedVideo], shared: false))
        dual.extraMotion = true
        XCTAssertTrue(PhotoKitLibrary.safe(dual, roles: [.photo, .pairedVideo], shared: false))
        let pending = PhotoKitLibrary.failure(PHPhotosError(.operationInterrupted))
        XCTAssertEqual(pending, .unknown)
        guard case .rejected = PhotoKitLibrary.failure(PHPhotosError(.userCancelled)) else {
            return XCTFail("explicit rejection should allow a retry")
        }
    }
}
