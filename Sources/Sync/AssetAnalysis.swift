import Foundation

// One version of one item. Nothing here is searchable until the entire
// item is settled, including the edited still if it exists.
struct AssetAnalysis {
    let asset: Asset
    var original: CachedAnalysis
    var edit = CachedAnalysis()
    let motion: ContentID?
    var failures = [(Part, Issue)]()

    init(_ asset: Asset, store: Store) throws {
        self.asset = asset
        func cached(_ part: Part) throws -> CachedAnalysis {
            try store.cached(asset.key, part: part, version: asset.revision)
        }
        original = try cached(.original)
        if asset.kind == .photo && asset.edited && asset.parts.contains(.edit) {
            edit = try cached(.edit)
        }
        motion = asset.parts.contains(.motion) ? try cached(.motion).content : nil
    }

    var lazyVideo: Bool {
        asset.kind == .video && original.info == nil && asset.duration > 10 && !asset.live
    }

    var pending: [Part] {
        if asset.kind == .video { return original.info == nil && !lazyVideo ? [.original] : [] }
        var parts = [Part]()
        if original.info == nil || original.content == nil || !original.visualReady { parts.append(.original) }
        if asset.edited && asset.parts.contains(.edit) && (edit.info == nil || !edit.visualReady) { parts.append(.edit) }
        return parts
    }

    mutating func read(_ part: Part, using index: LibraryIndex) async throws {
        if part == .edit {
            try await index.analyze(asset, part, into: &edit)
        } else {
            try await index.analyze(asset, part, into: &original)
        }
    }
}

extension LibraryIndex {
    fileprivate func analyze(_ asset: Asset, _ part: Part, into cache: inout CachedAnalysis) async throws {
        let needsHash = part == .original && cache.content == nil
        if cache.info != nil && asset.kind == .photo && (cache.visualReady || cache.limitedAt >= budget) {
            if needsHash { try await verifiedContent(asset, part, observed: &cache.content) }
            if !cache.visualReady { throw MediaError.overBudget }
            return
        }
        let file: Resource
        do {
            if let bytes = asset.resourceSizes[part], bytes > Resource.temporaryLimit {
                throw MediaError.originalTooLarge
            }
            file = try await resource(asset, part: part, cached: cache)
        } catch MediaError.originalTooLarge {
            if needsHash { try await verifiedContent(asset, part, observed: &cache.content) }
            throw MediaError.originalTooLarge
        }
        defer { withExtendedLifetime(file) {} }
        try check()
        if needsHash {
            try await verifiedContent(asset, part, local: file, observed: &cache.content)
        }
        if cache.info == nil {
            let info = try await Media.inspect(file.url, kind: asset.kind, native: asset.live)
            cache.info = info
            try await requireCurrent(asset)
            try store.saveInfo(info, key: asset.key, part: part, version: asset.revision)
        }
        guard asset.kind == .photo && !cache.visualReady else { return }
        let fp: Fingerprint?
        do { fp = try await fingerprint(file.url, previous: cache.previous) }
        catch MediaError.overBudget {
            try check()
            try store.noteLimit(budget, key: asset.key, part: part, version: asset.revision)
            throw MediaError.overBudget
        }
        cache.previous = fp
        cache.visualReady = true
        try await requireCurrent(asset)
        try store.savePrint(fp, key: asset.key, part: part, version: asset.revision)
    }
}
