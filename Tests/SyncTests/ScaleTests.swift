import XCTest

final class ScaleTests: SyncTestCase {
    func testHundredThousandAssets() async throws {
        let file = try SourceFile(folder: source, url: disk.put("a/test.jpg"), kind: .photo)
        func printAt(_ index: Int, size: Int = 100) -> Fingerprint {
            var values = [Float](repeating: 0, count: 1024)
            values[index] = 1
            return Fingerprint(width: size, height: size, vector: values, digest: Data([1]))
        }
        let plain = printAt(0)
        let last = printAt(1)
        let edited = printAt(2)
        let info = MediaInfo(kind: .photo)
        let bytes = ContentID(byteCount: 1024, digest: Data(repeating: 42, count: 32))
        var assets = [Asset]()
        let cold = Date()
        try store.transaction {
            for i in 0..<100_000 {
                let asset = Asset(id: "\(i)", name: "plain.jpg", kind: .photo, revision: "1", edited: i == 17, parts: i == 17 ? [.original, .edit] : [.original])
                assets.append(asset)
                try store.saveInfo(info, key: asset.key, part: .original, version: "1")
                try store.saveContent(bytes, key: asset.key, part: .original, version: "1")
                try store.savePrint(i == 99_999 ? last : plain, key: asset.key, part: .original, version: "1")
                if asset.edited {
                    try store.saveInfo(info, key: asset.key, part: .edit, version: "1")
                    try store.savePrint(edited, key: asset.key, part: .edit, version: "1")
                }
            }
        }
        // A warm catalog with edited media must not fetch their rendered movies.
        assets[17].live = true
        assets[17].parts.formUnion([.motion, .editMotion])
        assets[18] = Asset(id: "18", name: "clip.mov", kind: .video, revision: "1",
                           edited: true, parts: [.original, .edit])
        try store.saveInfo(MediaInfo(kind: .video), key: assets[18].key, part: .original, version: "1")
        let start = Date()
        do {
            let index = LibraryIndex(store, fake, encoder)
            try await index.refresh(assets) { _ in }
            let query = Date()
            let batch = [last, edited, plain, printAt(3), printAt(1, size: 101)]
                .map { Candidate(file: file, analysis: Analysis(info: info, print: $0)) }
            XCTAssertEqual(index.photoMatches(batch).map { $0.winner != nil }, [true, true, true, false, false])
            XCTAssertEqual(fake.reads.count, 0)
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
