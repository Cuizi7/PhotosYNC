import Foundation

// Historical identities are never added to the current Photos inventory.
// Index only direct resources of the chosen revision, never the files that
// happened to skip against it.
final class ConversionIndex {
    typealias Version = ConversionReport.Version
    private let store: Store
    private let content: [Version: ContentID]
    private var assets = [String: Asset]()
    private var resources = [String: [Part: ContentID]]()
    private var matches = [Part: [ContentID: Set<String>]]()
    private var hints = [ContentID: Set<String>]()
    private var originalHints = [ContentID: [String: Part]]()
    private var pairs = [String: PairRecord]()
    private var owners = [String: String]()
    private var identities = [String: String]()
    private var editedIdentities = [String: String]()
    private var covered = [Version: String]()
    private var current = Set<String>()
    private var removedImports = [String: String]()
    private let photos = PhotoMatrix()

    init(store: Store, catalog: [Asset], files: [LegacyFile], content: [Version: ContentID],
         originals: [String: [Part: ContentID]], removedPairs: Set<String>) throws {
        self.store = store
        self.content = content
        for asset in catalog {
            guard current.insert(asset.id).inserted else { throw StorageError("重复的图库身份") }
            assets[asset.id] = asset
        }
        var roles = [String: Set<MediaKind>]()
        for item in files {
            if let id = item.receipts.first, item.receipts.count == 1, let kind = item.kind {
                roles[id, default: []].insert(kind)
            }
        }
        try store.execute("SELECT record FROM pairs") { row in
            let pair = try JSONDecoder().decode(PairRecord.self, from: row.data(0) ?? Data())
            pairs[pair.identity] = pair
            identities[pair.target] = pair.identity
            if removedPairs.contains(pair.identity), !current.contains(pair.target),
               roles[pair.target] == [.photo, .video] {
                removedImports[pair.target] = pair.identity
            }
            if let revision = pair.revisions[pair.target], !revision.isEmpty,
               !current.contains(pair.target) || assets[pair.target]?.revision == revision {
                for (path, stamp) in pair.covered {
                    let version = Version(path: path, stamp: stamp)
                    guard covered[version] == nil else { throw StorageError("同一来源有多份实况核验记录") }
                    covered[version] = pair.target
                }
            }
            // v1 confirmRemoval clears the candidate list, retaining the
            // actual members. An ordinary completed review has no members.
            if pair.status != .verify, pair.candidateIDs == [], pair.details != nil {
                for old in pair.members {
                    guard owners[old] == nil, old != pair.target else { throw StorageError("旧清理归属冲突") }
                    owners[old] = pair.target
                }
            }
        }
        for var pair in pairs.values {
            pair.invalidateVerification()
            try store.save(pair)
        }
        var revisions = [String: Set<String>]()
        try store.execute("""
            SELECT key,revision,kind,width,digest,representation FROM analysis
            WHERE key GLOB 'asset:*' AND revision IS NOT NULL AND revision!=''
            AND ((kind IN ('vector','info') AND rule='sscd320-v1') OR
                 (kind='content' AND rule IN ('sha256-v1','confirmed-sha256-v1')))
            """) { row in
            let id = String(row.text(0)!.dropFirst(6))
            guard !id.isEmpty else { throw StorageError("旧图库分析缺少身份") }
            revisions[id, default: []].insert(row.text(1)!)
            if row.text(2) == "content", row.int(3) > 0, let digest = row.data(4), digest.count == 32 {
                let hash = ContentID(byteCount: row.int(3), digest: digest)
                hints[hash, default: []].insert(id)
                if let part = Part(rawValue: row.text(5)!), part == .original || part == .motion,
                   current.contains(id), assets[id]?.revision != row.text(1) {
                    originalHints[hash, default: [:]][id] = part
                }
            }
        }
        for (id, parts) in originals {
            guard let asset = assets[id], let revision = asset.revision, !revision.isEmpty else {
                throw StorageError("待核原件不在当前有版本的清单中")
            }
            for (part, hash) in parts {
                guard part == .original || (part == .motion && asset.live), asset.parts.contains(part),
                      hash.byteCount > 0, hash.digest.count == 32,
                      asset.resourceSizes[part].map({ $0 == hash.byteCount }) ?? true else {
                    throw StorageError("补充的图库原件与清单不符")
                }
                if let cached = try store.cached(asset.key, part: part, version: revision).content, cached != hash {
                    throw StorageError("同一图库版本的原件指纹冲突")
                }
                try store.saveContent(hash, key: asset.key, part: part, version: revision)
            }
        }
        let anchors = Set(try store.setting("catalogIDs")?.components(separatedBy: "\n") ?? [])
        for id in Set(revisions.keys).union(roles.keys).union(identities.keys).union(current) where owners[id] == nil {
            let pair = identities[id].flatMap { pairs[$0] }
            let revision = current.contains(id) ? assets[id]?.revision :
                pair?.revisions[id] ?? (revisions[id]?.count == 1 ? revisions[id]?.first : nil)
            let key = "asset:" + id
            let original = try store.cached(key, part: .original, version: revision)
            let kind = assets[id]?.kind ?? (pair != nil || roles[id]?.contains(.photo) == true ? .photo :
                roles[id]?.first ?? original.info?.kind)
            guard let kind else { continue }
            guard original.info == nil || original.info?.kind == kind else {
                throw StorageError("历史对象与原件类型冲突")
            }
            let edit = try store.cached(key, part: .edit, version: revision)
            let motion = kind == .photo ? try store.cached(key, part: .motion, version: revision).content : nil
            let editMotion = kind == .photo ? try store.cached(key, part: .editMotion, version: revision).content : nil
            var inferred = Asset(id: id, name: "", kind: kind, revision: revision,
                                 live: pair != nil || roles[id]?.count == 2 || motion != nil || editMotion != nil,
                                 edited: edit.content != nil || edit.visualReady || editMotion != nil,
                                 protected: true, inUserLibrary: false)
            if inferred.live { inferred.parts.insert(.motion) }
            if inferred.edited { inferred.parts.insert(.edit) }
            if editMotion != nil { inferred.parts.insert(.editMotion) }
            let asset = assets[id] ?? inferred
            assets[id] = asset
            if asset.live, let identity = original.info?.liveID {
                guard pair == nil || identity == pair?.identity else { throw StorageError("配对原件身份冲突") }
                identities[id] = identity
            }
            if let hash = original.content { register(id, .original, hash) }
            if asset.live, let motion { register(id, .motion, motion) }
            if asset.edited, asset.ambiguousEdit == nil, asset.parts.contains(.edit) {
                if asset.live { editedIdentities[id] = edit.info?.liveID }
                if let hash = edit.content { register(id, .edit, hash) }
                if asset.live, asset.parts.contains(.editMotion), let editMotion { register(id, .editMotion, editMotion) }
            }
            if kind == .photo, let bytes = original.content?.byteCount ?? asset.resourceSizes[.original],
               original.info != nil || current.contains(id) || roles[id] != nil || anchors.contains(id) || pair != nil {
                if original.visualReady, let fp = original.previous {
                    photos.append(fp, id: id, edited: asset.edited, bytes: bytes, present: current.contains(id))
                }
                if asset.edited, edit.visualReady, let fp = edit.previous {
                    photos.append(fp, id: id, edited: true, bytes: bytes, present: current.contains(id), original: false)
                }
            }
        }
    }

    private func register(_ id: String, _ part: Part, _ hash: ContentID) {
        resources[id, default: [:]][part] = hash
        matches[part, default: [:]][hash, default: []].insert(id)
    }
}

extension ConversionIndex {
    private struct Input {
        let file: LegacyFile
        let identity: String?
        let hash: ContentID?
        var sourceOnly = false
        var version: Version { file.version }
        var photo: Bool { file.kind == .photo }
        var edited: Bool { file.reasons.contains(SkipReason.edited.rawValue) }
    }

    private func input(_ file: LegacyFile) throws -> Input {
        let v = file.version
        let source = try store.cached(v.path, part: .original, version: v.stamp)
        let verified = content[v]
        if let verified, verified.digest.count != 32 || verified.byteCount != file.size ||
            (source.content != nil && verified != source.content) { throw StorageError("补充的来源指纹与版本不符") }
        if let verified, source.content == nil {
            // A later version may already occupy this cache slot.
            try store.execute("""
                INSERT OR IGNORE INTO analysis VALUES(?,'original','content',?,'sha256-v1',NULL,?,NULL,?)
                """, [.text(v.path), .text(v.stamp), .integer(verified.byteCount), .blob(verified.digest)])
        }
        let coveredOriginal = file.reasons.contains(SkipReason.edited.rawValue) ? nil : covered[v]
        let id = file.receipts.count == 1 ? file.receipts.first : coveredOriginal
        let identity = source.info?.liveID ?? id.flatMap { identities[$0] }
        let part: Part = file.kind == .photo || id.flatMap({ assets[$0] })?.live != true ? .original : .motion
        let original = id.flatMap { resources[$0]?[part] }
        // The v1 source cache could predate a late Photos commit. A source
        // read alone cannot establish which bytes Photos actually accepted.
        if !file.receipts.isEmpty, !source.confirmed, original == nil {
            // A removed pair with both receipts still proves the association.
            // Only a fresh read of that exact source version can prove a file
            // alias. It cannot reconstruct the unavailable Photos original.
            let sourceOnly = id.map { target in
                guard let pair = removedImports[target], owners[target] == nil else { return false }
                return source.info?.kind == file.kind && source.info?.liveID == pair
            } == true
            return Input(file: file, identity: identity, hash: sourceOnly ? verified : nil, sourceOnly: sourceOnly)
        }
        let hash = source.content ?? verified ?? original
        guard hash == nil || hash?.byteCount == file.size else { throw StorageError("来源内容长度与记录版本不符") }
        return Input(file: file, identity: identity, hash: hash)
    }

    func restore(_ files: [LegacyFile], report: inout ConversionReport) throws {
        var linked = Set<String>()
        var visual = [(Input, Fingerprint)]()
        var groups = [String: [Input]]()
        var removedFiles = [String: [Part: Set<ContentID>]]()
        func record(_ item: Input, _ link: FileLink?, _ reason: String, discard: Bool = false,
                    candidates: Set<String> = []) throws {
            if let link {
                try store.saveLink(link)
                report.relationships += 1
                if link.basis == .imported { report.receipts += 1 }
                if linked.insert(link.target).inserted, let asset = assets[link.target] {
                    try store.saveLinkedAsset(asset)
                    let cache = try store.cached(link.path, part: .original, version: link.stamp)
                    let fallback = !item.sourceOnly && link.basis == .imported && link.content != nil && link.matchedID == link.target &&
                        link.role == .still && cache.visualReady ? cache.previous : nil
                    try store.rememberRepresentative(asset, fallback: fallback)
                }
            }
            let outcome: ConversionReport.Entry.Outcome
            if item.hash == nil, item.file.receipts.isEmpty || item.sourceOnly { report.needsContent.append(item.version) }
            if link != nil && item.hash != nil { outcome = .linked }
            else if discard && item.hash != nil {
                outcome = .discarded
                report.discarded += 1
            } else {
                outcome = .unresolved
                report.unresolved += 1
            }
            let verifySkip = link == nil && item.file.receipts.isEmpty && candidates.count <= 1 &&
                !item.file.reasons.isEmpty && item.file.reasons.allSatisfy { SkipReason(rawValue: $0) != nil }
            report.entries.append(.init(path: item.version.path, stamp: item.version.stamp,
                                        rowids: item.file.rows.sorted(), target: link?.target, basis: link?.basis,
                                        outcome: outcome, reason: reason, candidates: candidates.sorted(), verifySkip: verifySkip))
        }
        func relation(_ item: Input, _ id: String, _ basis: LinkBasis, matched: String? = nil) -> FileLink {
            let live = assets[id]?.live == true
            return FileLink(path: item.version.path, stamp: item.version.stamp, target: id,
                            role: item.photo ? .still : live ? .motion : .video,
                            basis: basis, content: item.hash, identity: live ? item.identity ?? identities[id] : nil,
                            matchedID: matched)
        }
        func requestOriginal(_ id: String, _ part: Part, _ item: Input) {
            guard current.contains(id), let asset = assets[id], let revision = asset.revision, !revision.isEmpty,
                  asset.parts.contains(part), resources[id]?[part] == nil,
                  part == .motion ? asset.live && !item.photo : asset.kind == item.file.kind,
                  asset.resourceSizes[part].map({ $0 == item.file.size }) ?? true else { return }
            report.needsOriginal[id, default: []].insert(part)
        }
        func flushVisual() throws {
            guard !visual.isEmpty else { return }
            let results = photos.search(visual.map { $0.1 }, bytes: visual.map { $0.0.file.size })
            for ((item, _), result) in zip(visual, results) {
                if let winner = result.winner {
                    try record(item, relation(item, winner.id, .visual), "直接视觉覆盖且质量不低于来源")
                } else {
                    try record(item, nil, "未找到可证明覆盖的历史画面", discard: true)
                }
            }
            visual.removeAll(keepingCapacity: true)
        }
        // Populate original aliases before considering skips, irrespective of
        // which root occurred first. Never feed visual or edit skips back in.
        for file in files where !file.receipts.isEmpty {
            let item = try input(file)
            guard file.receipts.count == 1, let id = file.receipts.first, file.kind != nil else {
                try record(item, nil, "同一版本回执冲突或类型未知", candidates: file.receipts)
                continue
            }
            let owner = owners[id] ?? id
            let part: Part = !item.photo && assets[id]?.live == true ? .motion : .original
            if item.hash == nil, owner == id { requestOriginal(id, part, item) }
            if let hash = item.hash, owner == id {
                if let old = resources[id]?[part], hash != old {
                    let pending = Input(file: file, identity: item.identity, hash: nil)
                    try record(pending, relation(pending, id, .imported), "保留回执，来源与目标原件不符")
                    continue
                }
                if let identity = removedImports[id], item.identity == identity {
                    removedFiles[id, default: [:]][part, default: []].insert(hash)
                }
                if !item.sourceOnly { register(id, part, hash) }
            }
            let reason = item.sourceOnly
                ? (item.hash == nil ? "已移除实况保留回执，待核同版本来源" : "已移除实况保留回执，仅核实来源内容")
                : (item.hash == nil ? "保留回执，待补原件指纹" : "成功回执")
            try record(item, relation(item, owner, .imported, matched: id), reason)
            if !item.sourceOnly, item.photo, owner == id, let asset = assets[id], let source = try store.representative(id),
               source.content == nil, let fp = source.original?.fingerprint {
                photos.append(fp, id: id, edited: asset.edited, bytes: file.size, present: current.contains(id))
            }
        }
        for file in files where file.receipts.isEmpty {
            let item = try input(file)
            guard let hash = item.hash, let kind = file.kind else {
                try record(item, nil, "待补同版本来源证据")
                continue
            }
            guard !file.reasons.isEmpty, file.reasons.allSatisfy({ SkipReason(rawValue: $0) != nil }) else {
                try record(item, nil, "旧记录缺少可识别的跳过依据")
                continue
            }
            if file.reasons.contains(SkipReason.original.rawValue) {
                for (id, part) in originalHints[hash] ?? [:] { requestOriginal(id, part, item) }
            }
            if let identity = item.identity, !file.reasons.contains(SkipReason.visual.rawValue),
               pairs[identity] != nil || item.edited || file.reasons.contains(SkipReason.live.rawValue)
                || file.reasons.contains(SkipReason.removedLive.rawValue) || kind == .video ||
                matches[.original]?[hash]?.contains(where: { assets[$0]?.live == true }) == true {
                groups[identity, default: []].append(item)
                continue
            }
            let part: Part = item.edited ? .edit : .original
            let ids = Set((matches[part]?[hash] ?? []).filter { assets[$0]?.kind == kind && assets[$0]?.live == false })
            if ids.count == 1, let id = ids.first {
                try record(item, relation(item, id, item.edited ? .edited : .original), "同版本完整内容一致")
            } else if ids.count > 1 {
                try record(item, nil, "同一内容有多个历史对象", candidates: ids)
            } else if file.reasons.contains(SkipReason.visual.rawValue) {
                let analysis = try store.cached(item.version.path, part: .original, version: item.version.stamp)
                if analysis.visualReady, let fp = analysis.previous {
                    visual.append((item, fp))
                    if visual.count == 16 { try flushVisual() }
                }
                else { try record(item, nil, "待补来源视觉指纹") }
            } else {
                let clues = hints[hash] ?? []
                let sameName = file.reasons.contains(SkipReason.sameVideo.rawValue)
                try record(item, nil, sameName ? "仅文件名不能证明历史目标" :
                            clues.isEmpty ? "未找到相符的历史内容" : "仅有缓存线索，待核对角色或版本",
                           discard: clues.isEmpty && !file.reasons.isEmpty, candidates: clues)
            }
        }
        for identity in groups.keys.sorted() {
            let members = groups[identity]!
            var present = [Part: Set<ContentID>]()
            for item in members {
                let part: Part = item.edited ? (item.photo ? .edit : .editMotion) : (item.photo ? .original : .motion)
                present[part, default: []].insert(item.hash!)
            }
            for item in members {
                let first: Part = item.edited ? .edit : .original
                let second: Part = item.edited ? .editMotion : .motion
                let part = item.photo ? first : second
                let originalOnly = !item.edited && item.file.reasons.contains(SkipReason.original.rawValue)
                let ids = Set((matches[part]?[item.hash!] ?? []).filter { id in
                    let expected = item.edited ? editedIdentities[id] : identities[id]
                    guard assets[id]?.live == true, expected == nil || expected == identity else { return false }
                    if originalOnly, expected == identity { return true }
                    guard let other = resources[id]?[item.photo ? second : first] else { return false }
                    return present[item.photo ? second : first]?.contains(other) == true
                })
                if item.file.reasons.contains(SkipReason.removedLive.rawValue), !item.edited,
                   let target = pairs[identity]?.target, removedFiles[target]?[part]?.contains(item.hash!) == true {
                    try record(item, relation(item, target, .live), "已移除实况的同角色来源副本")
                } else if let target = covered[item.version], !item.edited, pairs[identity]?.target == target,
                   resources[target]?[part].map({ $0 == item.hash }) ?? true {
                    try record(item, relation(item, target, .live), "旧配对逐文件核验")
                } else if ids.count == 1, let target = ids.first {
                    if originalOnly {
                        try record(item, relation(item, target, .original), "实况单份原件的身份、角色和内容一致")
                    } else {
                        try record(item, relation(item, target, item.edited ? .edited : .live), "同一实况对象的两份资源一致")
                    }
                } else {
                    try record(item, nil, "实况两份资源待共同核验", candidates: ids.union(hints[item.hash!] ?? []))
                }
            }
        }
        try flushVisual()
        report.objects = linked.count
    }
}
