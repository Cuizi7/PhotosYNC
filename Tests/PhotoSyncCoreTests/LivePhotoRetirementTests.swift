import XCTest
@testable import PhotoSyncCore

final class LivePhotoRetirementTests: XCTestCase {
    func testRequiresExactResourcesButNotKnownMetadata() {
        let known = knownLivePhotoSnapshot()
        XCTAssertEqual(LivePhotoRetirementPolicy.evaluate(old: known, resourcePreserved: true), .eligible)
        XCTAssertNotEqual(LivePhotoRetirementPolicy.evaluate(old: known, resourcePreserved: false), .eligible)
        for key in ["caption", "keywords", "date", "location", "rating", "albums", "favorite", "hidden"] {
            var old = known
            switch key { case "caption": old.caption = .unknown
            case "keywords": old.keywords = .unknown; case "date": old.creationDate = .unknown
            case "location": old.location = .unknown; case "rating": old.rating = .unknown
            case "favorite": old.favorite = .unknown; case "hidden": old.hidden = .unknown; default: old.albumIDs = .unknown }
            XCTAssertEqual(LivePhotoRetirementPolicy.evaluate(old: old, resourcePreserved: true), .eligible, key)
        }
    }
    func testTitlesDoNotPreventRetirementOfPreservedResources() {
        let titles: [PreservedField<String>] = [.unknown, .emptyOrNotApplicable, .value("old title"), .value("different title")]
        for oldTitle in titles {
            var old = knownLivePhotoSnapshot(); old.title = oldTitle
            XCTAssertEqual(LivePhotoRetirementPolicy.evaluate(old: old, resourcePreserved: true), .eligible)
        }
    }
    func testEditsExtraResourcesAndSharedAreRetained() {
        for key in ["edit", "extra", "shared", "unknown-edit", "unknown-extra", "unknown-shared"] {
            var old = knownLivePhotoSnapshot()
            if key == "edit" { old.hasAdjustments = .value(true) }
            if key == "extra" { old.hasExtraResources = .value(true) }
            if key == "shared" { old.isSharedAlbum = .value(true) }
            if key == "unknown-edit" { old.hasAdjustments = .unknown }
            if key == "unknown-extra" { old.hasExtraResources = .unknown }
            if key == "unknown-shared" { old.isSharedAlbum = .unknown }
            XCTAssertNotEqual(LivePhotoRetirementPolicy.evaluate(old: old, resourcePreserved: true), .eligible)
        }
    }
    func testMergeAlbumsFlagsAndPreserveConflict() {
        var photo = knownLivePhotoSnapshot(), motion = knownLivePhotoSnapshot()
        photo.albumIDs = .value(["a"]); motion.albumIDs = .value(["b"])
        photo.favorite = .value(true); motion.hidden = .value(true)
        photo.creationDate = .value(Date(timeIntervalSince1970: 10)); motion.creationDate = .value(Date(timeIntervalSince1970: 20))
        let target = LivePhotoRetirementPolicy.mergeForCreation(photo: photo, motion: motion)
        XCTAssertEqual(target.albumIDs, .value(["a", "b"])); XCTAssertEqual(target.favorite, .value(true)); XCTAssertEqual(target.hidden, .value(true))
        XCTAssertEqual(target.creationDate, photo.creationDate)
        XCTAssertEqual(LivePhotoRetirementPolicy.evaluate(old: motion, resourcePreserved: true), .eligible)
    }
    func testDifferentMetadataDoesNotRetainExactOldResources() {
        var old = knownLivePhotoSnapshot()
        old.caption = .value("old caption"); old.title = .value("old title")
        old.creationDate = .value(Date(timeIntervalSince1970: 100.79))
        old.location = .value(.init(latitude: 10, longitude: 20, altitude: 22))
        old.favorite = .value(true); old.hidden = .value(true); old.rating = .value(3)
        old.keywords = .value(["old keyword"]); old.albumIDs = .value(["old album"])
        XCTAssertEqual(LivePhotoRetirementPolicy.evaluate(old: old, resourcePreserved: true), .eligible)
    }
}
