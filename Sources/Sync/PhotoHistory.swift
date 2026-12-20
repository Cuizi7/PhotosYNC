import Foundation

// Only the actual representative supplies visual evidence. Preserve the object
// independently of both the source cache and paths of lower-quality copies.
struct Representative: Codable {
    struct Picture: Codable {
        let width, height: Int
        let digest, values: Data

        init(_ fp: Fingerprint) {
            width = fp.width
            height = fp.height
            digest = fp.digest
            values = fp.vector.withUnsafeBytes { Data($0) }
        }

        var fingerprint: Fingerprint? {
            guard values.count == 1024 * MemoryLayout<Float>.size else { return nil }
            let vector = values.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            return Fingerprint(width: width, height: height, vector: vector, digest: digest)
        }
    }

    let original: Picture?
    let edit: Picture?
    let bytes: Int
    let content: ContentID?
    let motion: ContentID?
    let identity: String?
    let movie: MediaInfo?
}

extension Store {
    func representative(_ id: String) throws -> Representative? {
        var result: Representative?
        try execute("SELECT evidence FROM portraits WHERE target=?", [.text(id)]) { row in
            guard let data = row.data(0) else { throw StorageError("无法读取历史画面") }
            result = try PropertyListDecoder().decode(Representative.self, from: data)
        }
        return result
    }

    func rememberRepresentative(_ asset: Asset, fallback: Fingerprint? = nil, rendered: Fingerprint? = nil,
                                content: ContentID? = nil) throws {
        let original = try cached(asset.key, part: .original, version: asset.revision)
        let edit = asset.edited ? try cached(asset.key, part: .edit, version: asset.revision) : nil
        let motion = asset.live ? try cached(asset.key, part: .motion, version: asset.revision).content : nil
        let picture = (original.visualReady ? original.previous : nil) ?? fallback
        let edited = edit?.visualReady == true ? edit?.previous : rendered
        let actual = original.content ?? content
        let saved = Representative(original: picture.map(Representative.Picture.init),
                                   edit: edited.map(Representative.Picture.init),
                                   bytes: actual?.byteCount ?? asset.resourceSizes[.original] ?? 0,
                                   content: actual, motion: motion, identity: original.info?.liveID,
                                   movie: asset.kind == .video ? original.info : nil)
        let data = try PropertyListEncoder().encode(saved)
        try execute("INSERT OR REPLACE INTO portraits VALUES(?,?)", [.text(asset.id), .blob(data)])
    }
}

// Exact file aliases are scoped to their association. They never become
// original-resource evidence for a Photos operation.
struct AssociatedFiles {
    private struct Version: Hashable {
        let path: String
        let stamp: String
    }
    private var byVersion = [Version: FileLink]()
    private var byContent = [ContentID: [FileLink]]()
    private(set) var live = [String: [FileLink]]()

    mutating func add(_ link: FileLink, active: Bool, reuseName: Bool = false) {
        byVersion[Version(path: link.path, stamp: link.stamp)] = link
        if let identity = link.identity, link.role == .motion || link.role == .still {
            live[identity, default: []].append(link)
        }
        guard let content = link.content else { return }
        // When a live target still exists its current resources must prove a
        // skip. In particular a reverted edit must not match its old output.
        guard !active || link.matchedID != link.target || link.basis == .imported || (link.basis == .sameVideo && reuseName) else { return }
        byContent[content, default: []].append(link)
    }

    // Invalidation is rare. Walk existing links only then, including aliases
    // established earlier this round, without building another reverse index.
    func holdLinks(to target: String, in changes: IndexChanges) {
        for link in byVersion.values where link.target == target {
            changes.hold(link.content)
            changes.holdPair(link.identity)
        }
    }

    func contains(_ link: FileLink) -> Bool { byVersion[Version(path: link.path, stamp: link.stamp)] == link }

    func previous(_ file: SourceFile) -> FileLink? {
        byVersion[Version(path: file.fileKey, stamp: file.stamp)]
    }

    func alias(_ content: ContentID, file: SourceFile, present: (String) -> Bool,
               excluding: (String) -> Bool) -> FileLink? {
        let preferred = previous(file)?.target
        return byContent[content]?.filter { !excluding($0.target) && ($0.role == .still) == (file.kind == .photo) && $0.role != .raw }.min { a, b in
            if (a.target == preferred) != (b.target == preferred) { return a.target == preferred }
            if present(a.target) != present(b.target) { return present(a.target) }
            return a.target < b.target
        }
    }
}

extension FileLink {
    var reason: SkipReason {
        switch basis {
        case .imported, .original: return .original
        case .edited: return .edited
        case .sameVideo: return .sameVideo
        case .visual: return .visual
        case .live: return .live
        }
    }
}
