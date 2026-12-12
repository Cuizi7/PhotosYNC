import Foundation
import Accelerate

struct Analysis {
    let info: MediaInfo
    var print: Fingerprint?
}

struct Candidate {
    let file: SourceFile
    var analysis: Analysis
    var needsModel = false
    var info: MediaInfo { analysis.info }
}

final class LibraryIndex {
    let store: Store
    let library: PhotoLibrary
    let encoder: VisualEncoder
    let budget: Int
    private(set) var modelAvailable = true
    func modelFailed() { modelAvailable = false }
    private(set) var hasUnknownNative = false
    private(set) var groups = [String: [Asset]]()

    init(_ store: Store, _ library: PhotoLibrary, _ encoder: VisualEncoder, budget: Int = 2 << 30) {
        self.store = store
        self.library = library
        self.encoder = encoder
        self.budget = budget
    }

    private var photos = PhotoMatrix()
    private var videos = [String: [MediaInfo]]()
    private var longVideos = [String: [Asset]]()
    private var identified = Set<String>()
    private(set) var assets = [String: Asset]()
    private(set) var missing = Set<String>()
    var allowed: () -> Bool = { true }

    func refresh(_ catalog: [Asset], report: (ProgressSnapshot) -> Void) async throws {
        var pending = [(Asset, [Part])]()
        var status = ProgressSnapshot()
        status.total = catalog.count
        for asset in catalog {
            try check()
            assets[asset.id] = asset
            var needs = [Part]()
            for part in asset.edited && asset.kind == .photo ? [Part.original, .edit] : [.original] {
                let cache = try store.cached(asset.key, part: part, version: asset.revision)
                // A missing result never hides the other successful result.
                if cache.visualReady, let fp = cache.previous { photos.append(fp) }
                if let info = cache.info, info.kind == asset.kind {
                    if part == .original { rememberIdentity(asset, info) }
                    if asset.kind == .video { videos[asset.name, default: []].append(info) }
                    if asset.kind == .video || cache.visualReady { continue }
                } else if asset.kind == .video && asset.duration > 10 && !asset.live {
                    longVideos[asset.name, default: []].append(asset)
                    continue
                }
                needs.append(part)
            }
            if needs.isEmpty { status.checked += 1 } else { pending.append((asset, needs)) }
        }
        if !pending.isEmpty { report(status) }
        for (asset, parts) in pending {
            try check()
            var failed = false
            for part in parts {
                do {
                    try await analyze(asset, part)
                } catch is CancellationError { throw CancellationError() }
                catch let error as StorageError { throw error }
                catch let error as LibraryUnavailable { throw error }
                catch {
                    failed = true
                    if part == .original {
                        missing.insert(asset.id)
                        if asset.live && !identified.contains(asset.id) { hasUnknownNative = true }
                        if asset.kind == .video { videos[asset.name, default: []].append(MediaInfo(kind: .video)) }
                    }
                    if status.issues.count < 100 {
                        status.issues.append(Issue(stage: .library, path: asset.name.isEmpty ? asset.id : asset.name,
                                                   reason: error.localizedDescription))
                    }
                }
            }
            if failed { status.retryCount += 1 }
            status.checked += 1
            report(status)
        }
        // Photos can return the first filename used for identical video bytes.
        // Keep the successful source name even when that target is still visible.
        try store.forEachImport { path, version, id in
            let name = (path as NSString).lastPathComponent
            if let target = assets[id], !missing.contains(id) {
                guard target.kind == .video, target.name != name else { return }
            }
            let cached = try store.cached(path, part: .original, version: version)
            if let fp = cached.previous, cached.visualReady { photos.append(fp) }
            if let info = cached.info, info.kind == .video {
                videos[name, default: []].append(info)
            }
        }
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func analyze(_ asset: Asset, _ part: Part) async throws {
        let cached = try store.cached(asset.key, part: part, version: asset.revision)
        if cached.limitedAt >= budget, cached.info != nil { throw MediaError.overBudget }
        let file = try await library.resource(asset, part: part)
        defer { withExtendedLifetime(file) {} }
        try check()
        let info: MediaInfo
        if let known = cached.info {
            info = known
        } else {
            info = try await Media.inspect(file.url, kind: asset.kind, native: asset.live)
        }
        try check()
        guard try await library.lookup(asset.id) == asset else { throw SyncProblem("图库资源已变化") }
        if cached.info == nil {
            try store.saveInfo(info, key: asset.key, part: part, version: asset.revision)
            if part == .original { rememberIdentity(asset, info) }
        }
        if asset.kind == .video {
            videos[asset.name, default: []].append(info)
            return
        }
        if !cached.visualReady {
            let fp: Fingerprint?
            do { fp = try await fingerprint(file.url, previous: cached.previous) }
            catch MediaError.overBudget {
                try store.noteLimit(budget, key: asset.key, part: part, version: asset.revision)
                throw MediaError.overBudget
            }
            try check()
            guard try await library.lookup(asset.id) == asset else { throw SyncProblem("图库资源已变化") }
            try store.savePrint(fp, key: asset.key, part: part, version: asset.revision)
            if let fp { photos.append(fp) }
        }
    }

    func fingerprint(_ url: URL, previous: Fingerprint?) async throws -> Fingerprint? {
        guard modelAvailable else { throw MediaError.unavailable }
        do { return try await encoder.encode(url, budget: budget, previous: previous) }
        catch MediaError.unavailable {
            modelAvailable = false
            throw MediaError.unavailable
        }
    }

    private func rememberIdentity(_ asset: Asset, _ info: MediaInfo) {
        if let identity = info.liveID {
            identified.insert(asset.id)
            groups[identity, default: []].append(asset)
        } else if asset.live {
            hasUnknownNative = true
        }
    }

    func members(of identity: String) -> [Asset] { groups[identity] ?? [] }

    // Long videos skip Live Photo discovery, not the same-name metadata test.
    func prepareVideos(_ inputs: [Candidate]) async throws -> [Issue] {
        var failures = [Issue]()
        for item in inputs where item.info.kind == .video {
            let name = item.file.name
            for asset in longVideos.removeValue(forKey: name) ?? [] {
                try check()
                do { try await analyze(asset, .original) }
                catch {
                    if error is StorageError || error is LibraryUnavailable || error is CancellationError { throw error }
                    videos[name, default: []].append(MediaInfo(kind: .video))
                    failures.append(Issue(stage: .library, path: name, reason: error.localizedDescription))
                }
            }
        }
        return failures
    }

    func register(_ asset: Asset, analysis: Analysis, sourceName: String? = nil) throws {
        if assets.updateValue(asset, forKey: asset.id) == nil {
            rememberIdentity(asset, analysis.info)
            if let fp = analysis.print { photos.append(fp) }
            if asset.kind == .video {
                videos[asset.name, default: []].append(analysis.info)
                if let sourceName, sourceName != asset.name {
                    videos[sourceName, default: []].append(analysis.info)
                }
            }
        }
        try store.saveInfo(analysis.info, key: asset.key, part: .original, version: asset.revision)
        if let fp = analysis.print {
            try store.savePrint(fp, key: asset.key, part: .original, version: asset.revision)
        }
    }

    func matchesVideo(_ input: Candidate) -> Bool {
        videos[input.file.name, default: []].contains { Matching.sameVideo($0, input.info) }
    }

    func photoMatches(_ inputs: [Candidate]) -> [Bool] {
        var result = Array(repeating: false, count: inputs.count)
        let indices = inputs.indices.filter { inputs[$0].analysis.print?.vector.count == 1024 }
        for offset in stride(from: 0, to: indices.count, by: 8) {
            let batch = indices.dropFirst(offset).prefix(8)
            let matches = photos.search(batch.compactMap { inputs[$0].analysis.print })
            for (index, found) in zip(batch, matches) { result[index] = found }
        }
        return result
    }
}

extension Asset {
    var key: String { "asset:" + id }
}

struct CachedAnalysis {
    var info: MediaInfo?
    var visualReady = false
    var previous: Fingerprint?
    var limitedAt = 0

}

extension Store {
    func cached(_ key: String, part: Part, version: String?) throws -> CachedAnalysis {
        var result = CachedAnalysis()
        try execute("""
            SELECT kind,revision,payload,width,height,digest FROM analysis
            WHERE key=? AND representation=? AND rule='sscd320-v1'
            """, [.text(key), .text(part.rawValue)]) { row in
            let current = version != nil && version == row.text(1)
            if row.text(0) == "limit" {
                if current { result.limitedAt = row.int(3) }
            } else if row.text(0) == "info" {
                if current { result.info = try JSONDecoder().decode(MediaInfo.self, from: row.data(2) ?? Data()) }
            } else {
                result.visualReady = current
                if let data = row.data(2) {
                    guard data.count == 4096 else { throw StorageError("无效的视觉索引") }
                    result.previous = Fingerprint(width: row.int(3), height: row.int(4),
                                                 vector: data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) },
                                                 digest: row.data(5) ?? Data())
                }
            }
        }
        return result
    }

    func saveInfo(_ info: MediaInfo, key: String, part: Part, version: String?) throws {
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'info',?,'sscd320-v1',?,NULL,NULL,NULL)", [
            .text(key), .text(part.rawValue), version.map(Value.text) ?? .null, .blob(try JSONEncoder().encode(info))
        ])
    }

    func savePrint(_ fp: Fingerprint?, key: String, part: Part, version: String?) throws {
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'vector',?,'sscd320-v1',?,?,?,?)", [
            .text(key), .text(part.rawValue), version.map(Value.text) ?? .null,
            fp.map { .blob($0.vector.withUnsafeBytes { Data($0) }) } ?? .null,
            .integer(fp?.width ?? 0), .integer(fp?.height ?? 0), fp.map { .blob($0.digest) } ?? .null
        ])
    }

    func noteLimit(_ bytes: Int, key: String, part: Part, version: String?) throws {
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'limit',?,'sscd320-v1',NULL,?,NULL,NULL)",
                    [.text(key), .text(part.rawValue), version.map(Value.text) ?? .null, .integer(bytes)])
    }

    func forEachImport(_ body: (String, String, String) throws -> Void) throws {
        try execute("SELECT sourceID,relativePath,successStamp,successID FROM files WHERE successID IS NOT NULL") { row in
            let path = URL(fileURLWithPath: row.text(0)!, isDirectory: true).appendingPathComponent(row.text(1)!).path
            try body(path, row.text(2)!, row.text(3)!)
        }
    }
}

private final class PhotoMatrix {
    private final class Block {
        var values: [Float] = []
        var sizes: [(short: Int, long: Int)] = []
        init() { values.reserveCapacity(2048 * 1024) }
    }
    private var blocks = [Block]()

    func append(_ fp: Fingerprint) {
        guard fp.vector.count == 1024 else { return }
        if blocks.isEmpty || blocks.last?.sizes.count == 2048 { blocks.append(Block()) }
        let block = blocks[blocks.count - 1]
        block.values.append(contentsOf: fp.vector)
        block.sizes.append((min(fp.width, fp.height), max(fp.width, fp.height)))
    }

    // Each score must pass both dimension checks on that same reference.
    func search(_ queries: [Fingerprint]) -> [Bool] {
        var columns = [Float](repeating: 0, count: queries.count * 1024)
        vDSP_mtrans(queries.flatMap(\.vector), 1, &columns, 1, 1024, vDSP_Length(queries.count))
        var matches = queries.map { _ in false }
        var scores = [Float](repeating: 0, count: queries.count * 2048)
        for block in blocks {
            let count = block.sizes.count
            vDSP_mmul(block.values, 1, columns, 1, &scores, 1,
                      vDSP_Length(count), vDSP_Length(queries.count), 1024)
            for i in queries.indices where !matches[i] {
                let query = queries[i]
                let short = min(query.width, query.height), long = max(query.width, query.height)
                guard short > 0 else { continue }
                for j in 0..<count where scores[j * queries.count + i] >= 0.98 {
                    if block.sizes[j].short >= short, block.sizes[j].long >= long {
                        matches[i] = true
                        break
                    }
                }
            }
            if !matches.contains(false) { break }
        }
        return matches
    }
}
