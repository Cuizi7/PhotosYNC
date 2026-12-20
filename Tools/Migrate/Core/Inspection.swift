import Foundation

// Verification uses the real read pipeline on a throwaway copy. The adapter
// has no forwarding path for a save or removal, including pure-library pairs.
private final class ReadOnlyPhotos: PhotoLibrary {
    static let refusal = "迁移预演，不提交写入"
    let reader: PhotoLibrary
    private let assets: [Asset]
    private(set) var dependencies = Set<String>()
    var attempts = [(files: [SourceFile], identity: String?, upgrade: Bool, bytes: String)]()
    private var virtual = [String: (asset: Asset, files: [Part: Resource])]()
    var removal = false
    init(_ reader: PhotoLibrary, assets: [Asset]) {
        self.reader = reader
        self.assets = assets
    }
    func catalog() async throws -> [Asset] { assets }
    func areSharedAlbumCopies(_ ids: Set<String>) throws -> Bool { try reader.areSharedAlbumCopies(ids) }
    func changeCheck(for ids: Set<String>) -> () throws -> Void { reader.changeCheck(for: ids) }
    func lookup(_ id: String) async throws -> Asset? {
        if let item = virtual[id] { return item.asset }
        return try await reader.lookup(id)
    }
    func resource(_ asset: Asset, part: Part) async throws -> Resource {
        if let item = virtual[asset.id] {
            guard let file = item.files[part] else { throw MediaError.unavailable }
            return file
        }
        return try await reader.resource(asset, part: part)
    }
    func contentID(_ asset: Asset, part: Part) async throws -> ContentID {
        if virtual[asset.id] != nil { return try await resource(asset, part: part).contentID() }
        return try await reader.contentID(asset, part: part)
    }
    func playable(_ asset: Asset) async throws -> Bool {
        if let item = virtual[asset.id] { return item.asset.live }
        return try await reader.playable(asset)
    }
    func canRetire(_ asset: Asset) async throws -> Bool { false }
    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void, submittedRemoval: @escaping () -> Void) async -> Outcome {
        guard case .create(let upload) = change, allowed(),
              let primary = upload.photo ?? upload.video else {
            removal = true
            return .rejected(Self.refusal)
        }
        let id = "simulation-" + UUID().uuidString
        do {
            try upload.validateSources()
            try bind(id)
        } catch { return .sourceFailure(Issue(stage: .read, path: primary.name, error: error)) }
        // Compare proposed content, not which equivalent source happened to
        // finish first. Keep full filenames separately in the human report.
        let signature: String
        do {
            signature = try [upload.photo, upload.video].map {
                try $0?.contentID().digest.base64EncodedString() ?? "-"
            }.joined(separator: "/")
        } catch { return .sourceFailure(Issue(stage: .read, path: primary.name, error: error)) }
        dependencies.formUnion(upload.previous.map(\.id))
        if let natives = upload.replacing { dependencies.formUnion(natives.assets.keys) }
        attempts.append((upload.files, upload.identity, upload.upgrade != nil || upload.replacing != nil, signature))
        let live = upload.photo != nil && upload.video != nil
        var files = [Part.original: primary]
        if live { files[.motion] = upload.video }
        let item = Asset(id: id, name: primary.name, kind: upload.photo == nil ? .video : .photo,
                         revision: "preview", live: live, parts: Set(files.keys))
        virtual[id] = (item, files)
        return .saved(id)
    }
}

struct Inspection: Codable, Equatable {
    let catalog: [String: Asset]
    let sources: [String: String]
    let proposed: [String: String]
    let outcomes: [String]
    let blockers: [String]
    let invalidSources: [String]
    let recovered: [FileLink]
    let targetOriginals: [String: ContentID]

    static func == (lhs: Inspection, rhs: Inspection) -> Bool {
        sameCatalog(lhs.catalog, rhs.catalog) && lhs.sources == rhs.sources && lhs.outcomes == rhs.outcomes &&
            lhs.blockers == rhs.blockers && lhs.invalidSources == rhs.invalidSources &&
            lhs.recovered == rhs.recovered && lhs.targetOriginals == rhs.targetOriginals
    }
    var approved: Bool { blockers.isEmpty && !proposed.values.contains("unexplained") }

    private static func snapshot(_ assets: [Asset]) throws -> [String: Asset] {
        try Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { _, _ in throw StaleAsset() })
    }

    // Downloading a resource can reveal its size. Two known sizes must agree.
    private static func sameCatalog(_ old: [String: Asset], _ new: [String: Asset]) -> Bool {
        guard old == new else { return false }
        return old.allSatisfy { id, asset in
            asset.resourceSizes.allSatisfy { part, size in
                new[id]?.resourceSizes[part].map { $0 == size } ?? true
            }
        }
    }

    // An ImageIO failure alone can also mean permission loss or a transient
    // read error. Only exempt a readable, stable source that fails parsing again.
    private static func isInvalidSource(_ issue: Issue, stamp: String, roots: [SourceFolder]) async -> Bool {
        let url = URL(fileURLWithPath: issue.path, isDirectory: false)
        guard let root = roots.first(where: { $0.id == issue.sourceID }), let kind = MediaKind.of(url) else { return false }
        let reads = SourceReads()
        do {
            let file = try await reads.attributes(root.id, at: issue.path) {
                try SourceFile(folder: root, url: url, kind: kind)
            }
            guard file.stamp == stamp else { return false }
            return try await reads.perform(file, for: .metadata) { progress in
                if file.byteCount == 0 {
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    return try handle.read(upToCount: 1)?.isEmpty ?? true
                }
                _ = try Resource(url).contentID(progress: progress)
                do {
                    _ = try await Media.inspect(url, kind: kind, progress: progress)
                    return false
                } catch MediaError.invalid { return true }
            }
        } catch { return false }
    }

    static func run(candidate: URL, library: PhotoLibrary, assets: [Asset], encoder: VisualEncoder,
                    conversion: ConversionReport, save: ((Inspection, Store) throws -> Void)? = nil) async throws -> Inspection {
        let scratch = try Migration.workspace()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("verification.sqlite")
        try DatabaseFile(candidate).snapshot(to: copy)
        let store = try Store(at: copy)
        // At cutover, independently rediscover every skip added by the preview.
        // Otherwise a persisted alias can verify itself even after the edit changed.
        try store.transaction {
            for entry in conversion.entries where entry.verifySkip && entry.outcome == .linked {
                try store.execute("DELETE FROM links WHERE path=? AND stamp=? AND basis!='imported'",
                                  [.text(entry.path), .text(entry.stamp)])
            }
        }
        let roots = try store.sources().filter(\.enabled)
        let budget = try store.setting("budget").flatMap(Int.init) ?? (2 << 30)
        var catalog = try snapshot(assets)
        // A notification need not mean a new version. Keep a change guard for
        // undated assets whose content a relationship actually depends on.
        let undated = catalog.values.filter { $0.revision == nil }.map {
            ($0.id, library.changeCheck(for: [$0.id]))
        }
        let photos = ReadOnlyPhotos(library, assets: assets)
        let round = SyncRound(store: store, library: photos, encoder: encoder, budget: budget)
        let result = await round.run(sources: roots)
        let links = try store.links()
        let decisions = Dictionary(uniqueKeysWithValues: conversion.entries.map {
            (ConversionReport.Version(path: $0.path, stamp: $0.stamp), $0)
        })
        var invalidSources = [String]()
        var blockers = [String]()
        for issue in result.issues {
            if issue.code == .invalidMedia, issue.stage == .read, issue.sourceID != nil,
               let stamp = round.observed[issue.path], decisions[.init(path: issue.path, stamp: stamp)] == nil,
               await isInvalidSource(issue, stamp: stamp, roots: roots) {
                invalidSources.append(issue.path)
            } else if issue.reason != ReadOnlyPhotos.refusal && issue.code != .videoPreviouslyRejected &&
                        issue.code != .importedFileChanged && !issue.limited {
                blockers.append(issue.diagnosticKey)
            }
        }
        let after = try await snapshot(library.catalog())
        guard sameCatalog(catalog, after) else { throw StaleAsset() }
        for (id, asset) in after where !asset.resourceSizes.isEmpty {
            catalog[id]?.resourceSizes.merge(asset.resourceSizes) { known, _ in known }
        }
        let owners = Set(links.map(\.target)).union(photos.dependencies)
        for (id, check) in undated where owners.contains(id) { try check() }

        // Library issue details are capped, but the retry count covers every asset.
        if result.retryCount > 0 { blockers.append("retryPending") }
        if result.libraryChanges.deferred > 0 || result.libraryChanges.disappeared > 0 {
            blockers.append("libraryChanged")
        }
        if photos.removal || result.targets != photos.attempts.count || result.pending != nil { blockers.append("unexpectedWrite") }
        if !roots.isEmpty && (result.sources.count != roots.count || result.sources.contains { $0.state != .finished }) {
            blockers.append("incompleteScan")
        }
        let inactive = roots.isEmpty && (result.blockedStage == nil || (result.blockedStage == .completion && round.index.modelAvailable && round.didCompleteScan))
        if result.phase == .paused || (result.phase == .action && !inactive) { blockers.append("interrupted") }
        var proposed = [String: String]()
        var outcomes = [String]()
        for upload in photos.attempts {
            let keys = upload.files.map { ConversionReport.Version(path: $0.fileKey, stamp: $0.stamp) }
            let label = keys.isEmpty ? (upload.identity ?? upload.bytes) : keys.map(\.path).sorted().joined(separator: "\n")
            let previous = keys.compactMap { decisions[$0]?.outcome }
            if previous.contains(.linked) || previous.contains(.unresolved) {
                proposed[label] = "unexplained"
            } else if previous.contains(.discarded) {
                proposed[label] = "discarded"
            } else if upload.upgrade {
                proposed[label] = "upgrade"
            } else if keys.isEmpty {
                proposed[label] = "libraryPair"
            } else {
                proposed[label] = "new"
            }
            outcomes.append(upload.bytes + ":" + proposed[label]!)
        }
        // Admit only direct skips for the exact historical source version and
        // a current Photos ID. Neither a simulated asset nor a receipt qualifies.
        let recovered = links.filter { link in
            guard link.basis != .imported, link.target == link.matchedID, link.content != nil,
                  catalog[link.target] != nil, round.observed[link.path] == link.stamp,
                  let entry = decisions[.init(path: link.path, stamp: link.stamp)], entry.verifySkip else { return false }
            return entry.candidates.isEmpty || entry.candidates.contains(link.target)
        }.sorted { $0.path < $1.path }
        // A visual skip proves the source link, not the target's original bytes.
        var originals = [String: ContentID]()
        for target in Set(recovered.map(\.target)) {
            originals[target] = try store.representative(target)?.content
        }
        let inspection = Inspection(catalog: catalog, sources: round.observed, proposed: proposed,
                                    outcomes: outcomes.sorted(), blockers: blockers.sorted(),
                                    invalidSources: invalidSources.sorted(), recovered: recovered, targetOriginals: originals)
        if inspection.approved { try save?(inspection, store) }
        return inspection
    }
}
