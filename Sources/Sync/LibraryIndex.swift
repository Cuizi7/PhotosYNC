import Foundation
import Accelerate

struct Analysis {
    let info: MediaInfo
    var print: Fingerprint?
    var content: ContentID?
    var visualChecked = false
}

struct Candidate {
    let file: SourceFile
    var analysis: Analysis
    var needsModel = false
    var info: MediaInfo { analysis.info }
}

// A hash proves byte equality. Only an ordinary original can rule out
// participation in a Live Photo before the source tracks have been read.
private struct VideoOriginals {
    enum Evidence { case identical, ordinary, paired }

    private var byLength = [Int: [Data: Evidence]]()
    private var metadata = [String: MediaInfo]()
    private var unverifiedPairs = [String: Int]()
    private var pending = [Part: [Int?: [Asset]]]()

    mutating func identify(_ asset: Asset, info: MediaInfo, content: ContentID?) {
        metadata[asset.id] = info
        if info.liveID != nil && content == nil { unverifiedPairs[asset.id] = asset.resourceSizes[.original] }
        if let content { record(content, original: asset) }
    }

    mutating func record(_ content: ContentID, original: Asset? = nil, history: MediaInfo? = nil) {
        // Original pairing data overrides a duration estimate, in either load order.
        if let original { unverifiedPairs[original.id] = nil }
        let info = original.flatMap { metadata[$0.id] } ?? history
        let long = original.map { !$0.edited && $0.duration > 10 } ?? false
        let prior = evidence(for: content)
        let evidence: Evidence
        if prior == .paired || info?.liveID != nil {
            evidence = .paired
        } else if prior == .ordinary || (original?.live != true && (info != nil || long)) {
            evidence = .ordinary
        } else {
            evidence = .identical
        }
        byLength[content.byteCount, default: [:]][content.digest] = evidence
    }

    func evidence(for content: ContentID) -> Evidence? { byLength[content.byteCount]?[content.digest] }

    func canSkipTracks(_ content: ContentID) -> Bool {
        // Dequeuing a paired asset is not proof: a failed read leaves its identity unresolved.
        evidence(for: content) == .ordinary && !unverifiedPairs.values.contains(content.byteCount)
    }

    mutating func queue(_ asset: Asset, _ part: Part, size: Int? = nil) {
        pending[part, default: [:]][size ?? asset.resourceSizes[part], default: []].append(asset)
    }

    func hasLength(_ length: Int) -> Bool { byLength[length] != nil }
    func count(_ part: Part, _ length: Int?) -> Int { pending[part]?[length]?.count ?? 0 }
    mutating func take(_ part: Part, _ length: Int?) -> Asset? { pending[part]?[length]?.popLast() }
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

    init(_ store: Store, _ library: PhotoLibrary, _ encoder: VisualEncoder, budget: Int = 2 << 30,
         allowed: @escaping () -> Bool = { true }) {
        self.allowed = allowed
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
    let allowed: () -> Bool

    // Normal image analysis already obtains the original. Long movies and paired
    // motion are expensive, so only stream them for compatible source lengths.
    let exactPhotos = PhotoContentIndex()
    private var movies = VideoOriginals()
    private var editedVideos = [Int?: [Asset]]()
    private var editedLives = [String?: [Asset]]()
    private var signatures = [String: [Part: ContentID]]()
    private var unavailable = [MediaKind: Set<Int?>]()

    private func remember(_ id: ContentID, kind: MediaKind, asset: Asset? = nil, part: Part = .original) {
        if let asset { signatures[asset.id, default: [:]][part] = id }
        if kind == .photo {
            exactPhotos.insert(id, asset: asset, part: part)
        } else {
            movies.record(id, original: part == .original ? asset : nil)
        }
    }

    func signature(_ asset: Asset, _ part: Part) -> ContentID? { signatures[asset.id]?[part] }

    func loadContent(_ asset: Asset, _ part: Part) async throws {
        try check()
        let id = try await library.contentID(asset, part: part)
        try check()
        guard try await library.lookup(asset.id) == asset,
              asset.resourceSizes[part].map({ $0 == id.byteCount }) ?? true else {
            throw SyncProblem("图库原件在核对期间发生变化", code: .unverified)
        }
        try check()
        try store.saveContent(id, key: asset.key, part: part, version: asset.revision)
        remember(id, kind: part == .motion ? .video : asset.kind, asset: asset, part: part)
    }

    func contains(_ item: Candidate) -> Bool {
        guard let id = item.analysis.content else { return false }
        return item.file.kind == .photo ? exactPhotos.contains(id) : movies.evidence(for: id) != nil
    }

    func originalMatch(_ input: Candidate) -> OriginalMatch {
        if contains(input) { return .identical }
        if let sizes = unavailable[input.file.kind], sizes.contains(input.file.byteCount) || sizes.contains(nil) {
            return .missingEvidence
        }
        return .noMatch
    }

    func isOrdinaryVideo(_ id: ContentID) -> Bool { movies.canSkipTracks(id) }

    enum MovieCheck { case original, possiblePair, unpaired }

    func prepareMovie(_ file: SourceFile, check: MovieCheck, analyzer: SourceAnalyzer,
                      report: (Int, Int) -> Void) async throws -> (ContentID?, [Issue]) {
        let length = file.byteCount
        let searches: [(Part, Int?)]
        switch check {
        case .original: searches = [(.original, length), (.original, nil)]
        // Before Photos reports resource sizes, fetching every unknown movie
        // can download the entire video library just to assemble one Live Photo.
        case .possiblePair: searches = [(.original, length)]
        case .unpaired: searches = [(.original, nil), (.motion, length), (.motion, nil)]
        }
        let total = searches.reduce(0) { $0 + movies.count($1.0, $1.1) }
        let deferred = check == .possiblePair && movies.count(.original, nil) > 0
        guard total > 0 || deferred || movies.hasLength(length) else { return (nil, []) }
        let id = try await analyzer.content(of: file, input: Resource(file.url))
        func matched() -> Bool {
            guard let evidence = movies.evidence(for: id) else { return false }
            return check == .unpaired || evidence == .paired || movies.canSkipTracks(id)
        }
        var current = 0
        var issues = [Issue]()
        for (part, key) in searches {
            while !matched(), let asset = movies.take(part, key) {
                current += 1
                if signature(asset, part) != nil { continue }
                report(current, total)
                do { try await loadContent(asset, part) }
                catch {
                    if error is StorageError || error is LibraryUnavailable || error is CancellationError { throw error }
                    unavailable[.video, default: []].insert(key)
                    issues.append(Issue(stage: .library, path: asset.name, error: error))
                }
            }
        }
        return (id, issues)
    }

    @discardableResult
    func refresh(_ catalog: [Asset], report: (RoundResult) -> Void) async throws -> RoundResult {
        var pending = [(Asset, [Part])]()
        var status = RoundResult()
        status.total = catalog.count
        for asset in catalog {
            try check()
            assets[asset.id] = asset
            if asset.kind == .video, asset.inUserLibrary, asset.edited, asset.parts.contains(.edit) {
                let saved = try store.cached(asset.key, part: .edit, version: asset.revision)
                let size = asset.ambiguousEdit == .edit ? nil : asset.resourceSizes[.edit] ?? saved.content?.byteCount
                editedVideos[size, default: []].append(asset)
            }
            var needs = [Part]()
            if asset.parts.contains(.motion) {
                let part = Part.motion
                let saved = try store.cached(asset.key, part: part, version: asset.revision)
                if let id = saved.content { remember(id, kind: .video, asset: asset, part: part) }
                else { movies.queue(asset, part) }
            }
            for part in asset.edited && asset.parts.contains(.edit) && asset.kind == .photo ? [Part.original, .edit] : [.original] {
                let cache = try store.cached(asset.key, part: part, version: asset.revision)
                if part == .original, let id = cache.content { remember(id, kind: asset.kind, asset: asset, part: part) }
                // A missing result never hides the other successful result.
                if cache.visualReady, let fp = cache.previous, part == .edit || cache.content != nil {
                    appendPhoto(fp, asset: asset, part: part)
                }
                if let info = cache.info, info.kind == asset.kind {
                    if part == .original { rememberIdentity(asset, info) }
                    if asset.kind == .video {
                        videos[asset.name, default: []].append(info)
                        if cache.content == nil { movies.queue(asset, part) }
                        continue
                    }
                    if cache.visualReady && (part == .edit || cache.content != nil) { continue }
                } else if asset.kind == .video && asset.duration > 10 && !asset.live {
                    if cache.content == nil { movies.queue(asset, part) }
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
            var failures = [Issue]()
            for part in parts {
                do {
                    try await analyze(asset, part)
                } catch is CancellationError { throw CancellationError() }
                catch let error as StorageError { throw error }
                catch let error as LibraryUnavailable { throw error }
                catch {
                    if part == .original && signature(asset, part) == nil {
                        unavailable[asset.kind, default: []].insert(asset.resourceSizes[part])
                    }
                    let issue = Issue(stage: .library, path: asset.name.isEmpty ? asset.id : asset.name, error: error)
                    if part == .original {
                        missing.insert(asset.id)
                        if asset.live && !identified.contains(asset.id) { hasUnknownNative = true }
                        if asset.kind == .video { videos[asset.name, default: []].append(MediaInfo(kind: .video)) }
                    }
                    failures.append(issue)
                }
            }
            if !failures.isEmpty { status.recordLibraryIssues(failures) }
            status.checked += 1
            report(status)
        }
        // An edited identifier narrows candidates only. Never make it a native group member.
        for asset in catalog where asset.live && asset.inUserLibrary && asset.edited &&
                asset.parts.isSuperset(of: [.edit, .editMotion]) {
            try check()
            let edit = try store.cached(asset.key, part: .edit, version: asset.revision)
            editedLives[asset.ambiguousEdit == .edit ? nil : edit.info?.liveID, default: []].append(asset)
        }
        // Photos can return the first filename used for identical video bytes.
        // Keep the successful source name even when that target is still visible.
        var unconfirmed = [(path: String, stamp: String, target: Asset, part: Part, content: ContentID)]()
        try store.forEachImport { path, version, id in
            let cached = try store.cached(path, part: .original, version: version)
            if let content = cached.content, let kind = cached.info?.kind {
                if !cached.confirmed {
                    // A recovered or late receipt needs independent evidence from the saved resource.
                    guard let target = assets[id], target.kind == kind || target.live else { return }
                    let part: Part = target.live && kind == .video ? .motion : .original
                    if signature(target, part) == nil {
                        unconfirmed.append((path, version, target, part, content))
                        return
                    }
                    guard signature(target, part) == content else { return }
                    try store.confirmContent(path, version: version)
                }
                if kind == .photo { remember(content, kind: kind) }
            }
            restoreHistory(path: path, version: version, id: id, cached: cached)
        }
        for entry in unconfirmed where !missing.contains(entry.target.id) {
            try check()
            do {
                try await loadContent(entry.target, entry.part)
                if signature(entry.target, entry.part) == entry.content {
                    try store.confirmContent(entry.path, version: entry.stamp)
                    let cached = try store.cached(entry.path, part: .original, version: entry.stamp)
                    restoreHistory(path: entry.path, version: entry.stamp, id: entry.target.id, cached: cached)
                }
            } catch {
                if error is LibraryUnavailable || error is CancellationError || error is StorageError { throw error }
                status.addIssues([Issue(stage: .library, path: entry.target.name, error: error)])
            }
        }
        return status
    }

    private func restoreHistory(path: String, version: String, id: String, cached: CachedAnalysis) {
        if let info = cached.info, info.kind == .video, let content = cached.content {
            movies.record(content, history: info)
        }
        let name = (path as NSString).lastPathComponent
        if let target = assets[id], !missing.contains(id) {
            guard target.kind == .video, target.name != name else { return }
        }
        if let fp = cached.previous, cached.visualReady {
            photos.append(fp, edited: false, bytes: cached.content?.byteCount ?? Int(version.prefix { $0 != "/" }) ?? 0)
        }
        if let info = cached.info, info.kind == .video {
            videos[name, default: []].append(info)
        }
    }

    func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    func resource(_ asset: Asset, part: Part, cached: CachedAnalysis? = nil) async throws -> Resource {
        try check()
        let state = try cached ?? store.cached(asset.key, part: part, version: asset.revision)
        if state.originalLimit >= Resource.temporaryLimit { throw MediaError.originalTooLarge }
        do { return try await library.resource(asset, part: part) }
        catch MediaError.originalTooLarge {
            try check()
            if let revision = asset.revision {
                try store.noteOversizeOriginal(asset.key, part: part, revision: revision)
            }
            throw MediaError.originalTooLarge
        }
    }

    private func appendPhoto(_ fp: Fingerprint, asset: Asset, part: Part) {
        let bytes = signature(asset, .original)?.byteCount ?? asset.resourceSizes[.original] ?? 0
        photos.append(fp, edited: asset.edited, bytes: bytes, original: part == .original ? asset.id : nil)
    }

    private func analyze(_ asset: Asset, _ part: Part) async throws {
        let cached = try store.cached(asset.key, part: part, version: asset.revision)
        defer {
            // Even a failed hash backfill must not suppress an existing visual result.
            if part == .original, cached.content == nil, cached.visualReady, let fp = cached.previous {
                appendPhoto(fp, asset: asset, part: part)
            }
        }
        if cached.info != nil && asset.kind == .photo && (cached.visualReady || cached.limitedAt >= budget) {
            if part == .original && cached.content == nil { try await loadContent(asset, part) }
            if !cached.visualReady { throw MediaError.overBudget }
            return
        }
        let file: Resource
        do {
            if let bytes = asset.resourceSizes[part], bytes > Resource.temporaryLimit {
                throw MediaError.originalTooLarge
            }
            file = try await resource(asset, part: part, cached: cached)
        } catch MediaError.originalTooLarge {
            if part == .original && cached.content == nil { try await loadContent(asset, part) }
            throw MediaError.originalTooLarge
        }
        defer { withExtendedLifetime(file) {} }
        try check()
        if part == .original && signature(asset, part) == nil {
            let id = try file.contentID()
            try check()
            guard try await library.lookup(asset.id) == asset else { throw SyncProblem("图库资源已变化") }
            try check()
            try store.saveContent(id, key: asset.key, part: part, version: asset.revision)
            remember(id, kind: asset.kind, asset: asset, part: part)
        }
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
            if let fp { appendPhoto(fp, asset: asset, part: part) }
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
        if asset.kind == .video { movies.identify(asset, info: info, content: signature(asset, .original)) }
        if let identity = info.liveID {
            identified.insert(asset.id)
            groups[identity, default: []].append(asset)
        } else if asset.live {
            hasUnknownNative = true
        }
    }

    func members(of identity: String) -> [Asset] { groups[identity] ?? [] }

    func originalPrint(of target: Asset) throws -> Fingerprint? {
        let cached = try store.cached(target.key, part: .original, version: target.revision)
        return cached.visualReady ? cached.previous : nil
    }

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
                    failures.append(Issue(stage: .library, path: name, error: error))
                }
            }
        }
        return failures
    }

    func register(_ asset: Asset, analysis: Analysis, sourceName: String? = nil,
                  sourceSize: Int? = nil, motion: ContentID? = nil, motionSize: Int? = nil) throws {
        if assets.updateValue(asset, forKey: asset.id) == nil {
            rememberIdentity(asset, analysis.info)
            if let fp = analysis.print { photos.append(fp, edited: asset.edited, bytes: analysis.content?.byteCount ?? 0, original: asset.id) }
            if asset.kind == .video {
                videos[asset.name, default: []].append(analysis.info)
                if let sourceName, sourceName != asset.name {
                    videos[sourceName, default: []].append(analysis.info)
                }
            }
        }
        if let content = analysis.content {
            remember(content, kind: asset.kind, asset: asset)
            try store.saveContent(content, key: asset.key, part: .original, version: asset.revision)
        } else if asset.kind == .video {
            movies.queue(asset, .original, size: sourceSize)
        }
        if let motion {
            remember(motion, kind: .video, asset: asset, part: .motion)
            try store.saveContent(motion, key: asset.key, part: .motion, version: asset.revision)
        } else if asset.live {
            movies.queue(asset, .motion, size: motionSize)
        }
        try store.saveInfo(analysis.info, key: asset.key, part: .original, version: asset.revision)
        if analysis.print != nil || analysis.visualChecked {
            try store.savePrint(analysis.print, key: asset.key, part: .original, version: asset.revision)
        }
    }

    func editedCandidates(_ identity: String) -> [Asset] {
        (editedLives[identity] ?? []) + (editedLives[nil] ?? [])
    }

    func matchesEditedLive(_ identity: String, photo: ContentID, motion: ContentID) async throws -> Bool {
        let matcher = EditedOutputs(library: library, check: check)
        let input = EditedInput.live(identity: identity, photo: photo, motion: motion)
        return try await matcher.match(input, among: editedCandidates(identity), read: editedContent) != nil
    }

    func matchesEditedVideo(_ content: ContentID) async throws -> Bool {
        let sized = editedVideos[content.byteCount] ?? []
        let unknown = editedVideos[nil] ?? []
        let matcher = EditedOutputs(library: library, check: check)
        let unmeasured = Set(unknown.map(\.id))
        var measured = Set<String>()
        defer {
            if !measured.isEmpty {
                editedVideos[nil] = unknown.filter { !measured.contains($0.id) }
            }
        }
        return try await matcher.match(.video(content), among: sized + unknown) { asset, part in
            let id = try await self.editedContent(asset, part)
            if asset.revision != nil, unmeasured.contains(asset.id) {
                self.editedVideos[id.byteCount, default: []].append(asset)
                measured.insert(asset.id)
            }
            return id
        } != nil
    }

    private func editedContent(_ asset: Asset, _ part: Part) async throws -> ContentID {
        let saved = try store.cached(asset.key, part: part, version: asset.revision)
        if let content = saved.content { return content }
        try check()
        let content = try await library.contentID(asset, part: part)
        try check()
        guard try await library.lookup(asset.id) == asset,
              asset.resourceSizes[part].map({ $0 == content.byteCount }) ?? true else {
            throw SyncProblem("图库编辑版本已变化", code: .unverified)
        }
        try check()
        try store.saveContent(content, key: asset.key, part: part, version: asset.revision)
        return content
    }

    func matchesVideo(_ input: Candidate) -> Bool {
        videos[input.file.name, default: []].contains { Matching.sameVideo($0, input.info) }
    }

    func photoMatches(_ inputs: [Candidate]) -> [PhotoMatch] {
        var result = Array(repeating: PhotoMatch(), count: inputs.count)
        let indices = inputs.indices.filter { inputs[$0].analysis.print?.vector.count == 1024 }
        for offset in stride(from: 0, to: indices.count, by: 8) {
            let batch = indices.dropFirst(offset).prefix(8)
            let matches = photos.search(batch.compactMap { inputs[$0].analysis.print }, bytes: batch.map { inputs[$0].file.byteCount })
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
    var originalLimit = 0
    var confirmed = false
    var content: ContentID?
}

extension Store {
    // A missing member can postpone its known group. An old identity can
    // never prove a match, authorize an import or qualify an item for cleanup.
    func previousPairIdentity(at path: String) throws -> String? {
        var identity: String?
        try execute("SELECT payload FROM analysis WHERE key=? AND representation='original' AND kind='info'",
                    [.text(path)]) { row in
            if let data = row.data(0) { identity = try JSONDecoder().decode(MediaInfo.self, from: data).liveID }
        }
        return identity
    }

    func cached(_ key: String, part: Part, version: String?) throws -> CachedAnalysis {
        var result = CachedAnalysis()
        try execute("""
            SELECT kind,revision,payload,width,height,digest,rule FROM analysis
            WHERE key=? AND representation=? AND ((kind IN ('info','vector') AND rule='sscd320-v1')
              OR (kind='content' AND rule IN ('sha256-v1','confirmed-sha256-v1'))
              OR (kind='limit' AND rule='memory-v2') OR (kind='originalLimit' AND rule='temporary-v1'))
            """, [.text(key), .text(part.rawValue)]) { row in
            let current = version != nil && version == row.text(1)
            if row.text(0) == "content" {
                if current, row.int(3) > 0, let data = row.data(5), data.count == 32 {
                    result.content = ContentID(byteCount: row.int(3), digest: data)
                    result.confirmed = row.text(6) == "confirmed-sha256-v1"
                }
            } else if row.text(0) == "originalLimit" {
                if current { result.originalLimit = row.int(3) }
            } else if row.text(0) == "limit" {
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

    func saveContent(_ id: ContentID, key: String, part: Part, version: String?) throws {
        guard let version else { return }
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'content',?,'sha256-v1',NULL,?,NULL,?)", [
            .text(key), .text(part.rawValue), .text(version), .integer(id.byteCount), .blob(id.digest)
        ])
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
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'limit',?,'memory-v2',NULL,?,NULL,NULL)",
                    [.text(key), .text(part.rawValue), version.map(Value.text) ?? .null, .integer(bytes)])
    }

    func noteOversizeOriginal(_ key: String, part: Part, revision: String) throws {
        try execute("INSERT OR REPLACE INTO analysis VALUES(?,?,'originalLimit',?,'temporary-v1',NULL,?,NULL,NULL)",
                    [.text(key), .text(part.rawValue), .text(revision), .integer(Resource.temporaryLimit)])
    }
}

private final class PhotoMatrix {
    private final class Block {
        var values: [Float] = []
        var sizes: [PhotoQuality] = []
        var originals = [String?]()
        init() { values.reserveCapacity(2048 * 1024) }
    }
    private var blocks = [Block]()

    func append(_ fp: Fingerprint, edited: Bool, bytes: Int, original: String? = nil) {
        guard fp.vector.count == 1024 else { return }
        if blocks.isEmpty || blocks.last?.sizes.count == 2048 { blocks.append(Block()) }
        let block = blocks[blocks.count - 1]
        block.values.append(contentsOf: fp.vector)
        block.sizes.append(PhotoQuality(fp, edited: edited, bytes: bytes))
        block.originals.append(original)
    }

    // Each score must pass both dimension checks on that same reference.
    func search(_ queries: [Fingerprint], bytes: [Int]) -> [PhotoMatch] {
        var columns = [Float](repeating: 0, count: queries.count * 1024)
        vDSP_mtrans(queries.flatMap(\.vector), 1, &columns, 1, 1024, vDSP_Length(queries.count))
        var matches = queries.map { _ in PhotoMatch() }
        var scores = [Float](repeating: 0, count: queries.count * 2048)
        for block in blocks {
            let count = block.sizes.count
            vDSP_mmul(block.values, 1, columns, 1, &scores, 1,
                      vDSP_Length(count), vDSP_Length(queries.count), 1024)
            for i in queries.indices where !matches[i].duplicate {
                let source = PhotoQuality(queries[i], bytes: bytes[i])
                for j in 0..<count {
                    let score = scores[j * queries.count + i]
                    guard score >= Matching.threshold else { continue }
                    matches[i].consider(block.sizes[j], original: block.originals[j], source: source, score: score)
                    if matches[i].duplicate { break }
                }
            }
            if matches.allSatisfy(\.duplicate) { break }
        }
        return matches
    }
}
