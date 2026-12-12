import XCTest

final class ScaleTests: XCTestCase {
    func testHundredThousandAssets() async throws {
        let disk = try FixtureDirectory()
        let store = try Store(at: disk.database)
        let fake = FakeLibrary()
        let encoder = VisualEncoder(modelURL: Fixtures.model)
        let source = try disk.put("source/test.jpg")
        let file = try SourceFile(folder: SourceFolder(source.deletingLastPathComponent()), url: source, kind: .photo)
        func printAt(_ index: Int, size: Int = 100) -> Fingerprint {
            var values = [Float](repeating: 0, count: 1024)
            values[index] = 1
            return Fingerprint(width: size, height: size, vector: values, digest: Data([1]))
        }
        let plain = printAt(0)
        let last = printAt(1)
        let edited = printAt(2)
        let info = MediaInfo(kind: .photo)
        var assets = [Asset]()
        let cold = Date()
        try store.transaction {
            for i in 0..<100_000 {
                let asset = Asset(id: "\(i)", name: "plain.jpg", kind: .photo, revision: "1", edited: i == 17)
                assets.append(asset)
                try store.saveInfo(info, key: asset.key, part: .original, version: "1")
                try store.savePrint(i == 99_999 ? last : plain, key: asset.key, part: .original, version: "1")
                if asset.edited {
                    try store.saveInfo(info, key: asset.key, part: .edit, version: "1")
                    try store.savePrint(edited, key: asset.key, part: .edit, version: "1")
                }
            }
            try store.saveInfo(info, key: file.fileKey, part: .original, version: file.stamp)
            try store.savePrint(printAt(3), key: file.fileKey, part: .original, version: file.stamp)
        }
        let historical = Change.create(Import(files: [file], photo: Resource(file.url)))
        try store.begin(historical)
        try store.confirm(Intent(historical), id: "past")
        let start = Date()
        var writes = 0
        try store.execute("SELECT total_changes()") { writes = $0.int(0) }
        do {
            let index = LibraryIndex(store, fake, encoder)
            try await index.refresh(assets) { _ in }
            let query = Date()
            let batch = [last, edited, printAt(3), printAt(4), printAt(1, size: 101)]
                .map { Candidate(file: file, analysis: Analysis(info: info, print: $0)) }
            XCTAssertEqual(index.photoMatches(batch), [true, true, true, false, false])
            XCTAssertEqual(fake.reads.count, 0)
            try store.execute("SELECT total_changes()") { XCTAssertEqual($0.int(0) - writes, 0) }
            print("100k seed \(start.timeIntervalSince(cold))s, warm \(query.timeIntervalSince(start))s, query \(Date().timeIntervalSince(query))s")
        }
        let delta = Date()
        assets[999].revision = "2"
        fake.items["999"] = .init(asset: assets[999], files: [.original: Fixtures.original("plain.jpg")])
        let rebuilt = LibraryIndex(store, fake, encoder)
        try await rebuilt.refresh(assets) { _ in }
        XCTAssertEqual(fake.reads.map(\.id), ["999"])
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("100k single delta \(Date().timeIntervalSince(delta))s, high water \(usage.ru_maxrss / 1048576) MiB")
    }
}
