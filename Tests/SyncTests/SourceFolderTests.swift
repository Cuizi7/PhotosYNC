import XCTest

final class SourceFolderTests: XCTestCase {
    func testProbeDistinguishesMissingFromInvalidRootAndCanRecover() async throws {
        let disk = try FixtureDirectory()
        let folder = SourceFolder(disk.root.appendingPathComponent("volume/photos", isDirectory: true))
        let reads = SourceReads()
        guard case .offline = try await folder.probe(using: reads) else { return XCTFail("missing volume") }
        _ = try disk.directory("volume/photos")
        guard case .ready = try await folder.probe(using: reads) else { return XCTFail("readable root") }

        let file = SourceFolder(try disk.put("image.jpg"))
        guard case .failed(let issue) = try await file.probe(using: reads) else {
            return XCTFail("A regular file is not a missing volume")
        }
        XCTAssertEqual(issue.sourceID, file.id)
        XCTAssertEqual(issue.stage, .access)
    }

    func testReadOnlyTree() async throws {
        let disk = try FixtureDirectory()
        let root = try disk.directory("src")
        let actual = try disk.put("src/a.HEIC", "paired.heic")
        try disk.put("src/b.MOV", "paired.mov")
        for name in [".secret.jpg", "RAW.dng", "x.xmp", "a.PSD", "Example.app/real.jpg", "sub/one.jpg"] {
            try disk.put("src/" + name)
        }
        for ext in ["tif", "TIFF", "PsD", "raw", "DNG", "cr2", "CR3", "nef", "arw", "raf", "orf", "rw2", "pef", "xyz"] {
            try disk.put("src/extra." + ext)
            try disk.put("src/sub/raw." + ext)
        }
        let link = root.appendingPathComponent("other")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disk.root)
        func inventory() throws -> [String: Data] {
            var values: [String: Data] = [:]
            for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
                let url = root.appendingPathComponent(name)
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let isFile = attrs[.type] as? FileAttributeType == .typeRegular
                values[name + String(describing: attrs[.modificationDate])] = isFile ? try Data(contentsOf: url) : Data()
            }
            return values
        }
        let before = try inventory()
        let source = SourceFolder(root)
        let page = try await source.list(root)
        XCTAssertEqual(page.files.map(\.name).sorted(), ["a.HEIC", "b.MOV"])
        XCTAssertEqual(page.folders.map(\.lastPathComponent), ["sub"])
        let sub = try await source.list(XCTUnwrap(page.folders.first))
        XCTAssertEqual(sub.files.map(\.name), ["one.jpg"])
        XCTAssertEqual(try inventory(), before)
        let alias = SourceFolder(URL(fileURLWithPath: "/private" + root.path, isDirectory: true))
        if root.path.hasPrefix("/var/") {
            XCTAssertEqual(alias.id, source.id)
            XCTAssertEqual(try SourceFile(folder: alias, url: actual, kind: .photo).fileKey,
                           page.files.first { $0.name == "a.HEIC" }?.fileKey)
        }
        XCTAssertTrue(source.overlaps(SourceFolder(root.appendingPathComponent("sub"))))
        XCTAssertFalse(source.overlaps(SourceFolder(disk.root.appendingPathComponent("src2"))))
        XCTAssertThrowsError(try SourceFolder(link.appendingPathComponent("src")).check())
        do {
            _ = try await source.list(disk.root)
            XCTFail("Should not enumerate outside the registered source")
        } catch {}
    }

    func testVersionChange() throws {
        let disk = try FixtureDirectory()
        let file = try disk.put("data/one.jpg")
        let original = try SourceFile(folder: SourceFolder(file.deletingLastPathComponent()), url: file, kind: .photo)
        try original.validate()
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try original.validate())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: Fixtures.original("plain.jpg"))
        XCTAssertThrowsError(try original.validate())
    }

    func testDataVolumeAliasSharesSourceIdentity() throws {
        var a = stat(), b = stat()
        let data = "/System/Volumes/Data/Users"
        guard lstat("/Users", &a) == 0, lstat(data, &b) == 0,
              a.st_dev == b.st_dev && a.st_ino == b.st_ino else { return }
        let first = SourceFolder(URL(fileURLWithPath: "/Users/PhotosYNC-Test", isDirectory: true))
        let alias = SourceFolder(URL(fileURLWithPath: data + "/PhotosYNC-Test", isDirectory: true))
        XCTAssertEqual(first.id, alias.id)
        XCTAssertTrue(first.overlaps(alias))
    }
}
