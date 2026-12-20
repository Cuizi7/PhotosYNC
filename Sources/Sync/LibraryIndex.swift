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
    private var videos = [String: [(id: String, info: MediaInfo)]]()
    private var originals = [MediaKind: [ContentID: Set<String>]]()
    private(set) var archived = [String: Asset]()
    private(set) var associated = AssociatedFiles()
    private var longVideos = [String: [Asset]]()
    private(set) var assets = [String: Asset]()
    private(set) var missing = Set<String>()
    let allowed: () -> Bool

    // Normal image analysis already obtains the original. Long movies and paired
    // motion are expensive, so only stream them for compatible source lengths.
    let exactPhotos = PhotoContentIndex()
    private var movies = VideoOriginals()
    private(set) lazy var edits = EditedOutputs(index: self)
    private var signatures = [String: [Part: ContentID]]()
    private var unavailable = [MediaKind: Set<Int?>]()
    private var undatedChecks = [String: UndatedReview]()
    private var undatedPrints = [String: [Part: Fingerprint]]()
    private var failedAssets = Set<String>()
    private var failedVideoNames = Set<String>()
    private var affectedFiles = Set<ContentID>()
    let changes = IndexChanges()

    func presence(of id: String) -> RelationshipPresence.State {
        changes.presence(id) ?? (assets[id] == nil ? .missing : .present)
    }

    func currentAsset(_ id: String) -> Asset? { changes.isInvalid(id) ? nil : assets[id] }

    func shouldDefer(_ input: Candidate) -> Bool {
        changes.affects(input) || associated.previous(input.file).map { changes.isInvalid($0.target) } == true
    }

    // Keep direct evidence only to withhold an unsafe import. Matrix entries
    // from these versions are excluded from winners and replacement plans.
    private func holdEvidence(_ item: AssetAnalysis) {
        let asset = item.asset
        changes.hold(item.original.content)
        changes.hold(item.motion)
        changes.hold(item.edit.content)
        changes.holdPair(item.original.info?.liveID)
        changes.holdPair(item.edit.info?.liveID)
        for cached in [item.original, item.edit] where cached.visualReady {
            if let fp = cached.previous {
                photos.append(fp, id: asset.id, edited: asset.edited, bytes: item.original.content?.byteCount ?? 0)
            }
        }
    }

    func invalidate(_ asset: Asset) async throws {
        guard !changes.isInvalid(asset.id) else { return }
        let current = try await reviewAsset(asset)
        invalidatePublished(asset, current: current)
    }

    private func invalidatePublished(_ asset: Asset, current: Asset?) {
        guard !changes.isInvalid(asset.id) else { return }
        changes.invalidate(asset, current: current)
        for content in signatures[asset.id, default: [:]].values { changes.hold(content) }
        associated.holdLinks(to: asset.id, in: changes)
        for (identity, members) in groups where members.contains(where: { $0.id == asset.id }) {
            changes.holdPair(identity)
        }
    }

    private func remember(_ id: ContentID, kind: MediaKind, asset: Asset? = nil, part: Part = .original) {
        if let asset {
            signatures[asset.id, default: [:]][part] = id
            originals[kind, default: [:]][id, default: []].insert(asset.id)
        }
        if kind == .photo {
            exactPhotos.insert(id, asset: asset, part: part)
        } else {
            movies.record(id, original: part == .original ? asset : nil)
        }
    }

    func signature(_ asset: Asset, _ part: Part) -> ContentID? {
        guard currentAsset(asset.id) == asset else { return nil }
        return signatures[asset.id]?[part]
    }

    // Keep the scan's matching indexes immutable. Only the review uses the
    // current version, and its evidence must be keyed by that version.
    func reviewAsset(_ listed: Asset) async throws -> Asset? {
        try check()
        let state = try await library.state(of: listed)
        try check()
        switch state {
        case .unchanged: return listed
        case .changed(let current):
            // A change in roles or edit state need not advance modificationDate.
            // Expire only this obsolete version. Receipts and portraits live independently.
            if let revision = listed.revision, current.revision == revision {
                try store.execute("""
                    UPDATE analysis SET revision=NULL WHERE key=? AND revision=?
                    AND kind IN ('info','content','vector','limit','originalLimit')
                    """, [.text(listed.key), .text(revision)])
            }
            return current
        case .missing:
            if assets[listed.id] == listed { invalidatePublished(listed, current: nil) }
            return nil
        }
    }

    func requireCurrent(_ asset: Asset) async throws {
        guard try await reviewAsset(asset) == asset else { throw StaleAsset() }
        try undatedChecks[asset.id]?.check()
    }

    // Only a version change can keep an unconfirmed digest as a reason
    // to wait. A failed size check never enters the exact-match index.
    @discardableResult
    func verifiedContent(_ asset: Asset, _ part: Part, local: Resource? = nil,
                         observed: inout ContentID?) async throws -> ContentID {
        try check()
        let id: ContentID
        if let local { id = try local.contentID() }
        else { id = try await library.contentID(asset, part: part) }
        do { try await requireCurrent(asset) }
        catch let change as StaleAsset {
            observed = id
            throw change
        }
        guard asset.resourceSizes[part].map({ $0 == id.byteCount }) ?? true else {
            affectedFiles.insert(id)
            throw SyncProblem("图库资源大小与清单不符", code: .unverified)
        }
        try store.saveContent(id, key: asset.key, part: part, version: asset.revision)
        observed = id
        return id
    }

    func loadContent(_ asset: Asset, _ part: Part) async throws {
        let id = try await demandContent(asset, part)
        remember(id, kind: part == .motion ? .video : asset.kind, asset: asset, part: part)
    }

    private func demandContent(_ asset: Asset, _ part: Part) async throws -> ContentID {
        var observed: ContentID?
        do {
            return try await verifiedContent(asset, part, observed: &observed)
        } catch let change as StaleAsset {
            try await invalidate(asset)
            changes.hold(observed)
            throw change
        }
    }

    func exactMatch(_ file: SourceFile, content: ContentID?) -> Match? {
        guard let content else { return nil }
        if let ids = originals[file.kind]?[content]?.filter({ !changes.isInvalid($0) }), !ids.isEmpty {
            let preferred = associated.previous(file)?.target
            let id = preferred.flatMap { ids.contains($0) ? $0 : nil }
                ?? ids.filter { assets[$0] != nil }.min() ?? ids.min()!
            return Match(target: id, reason: .original)
        }
        if let link = associated.alias(content, file: file, present: { assets[$0] != nil }, excluding: changes.isInvalid) {
            return Match(target: link.target, reason: link.reason, matchedID: link.matchedID)
        }
        return nil
    }

    // A batch can outlive an asset it selected. Reconsider only the input
    // that lost a candidate, never all source files or the entire catalog.
    func currentMatch(_ match: PhotoMatch, for input: Candidate) -> PhotoMatch {
        if let winner = match.winner, changes.isInvalid(winner.id) { return photoMatches([input])[0] }
        if match.lower.contains(where: changes.isInvalid) { return photoMatches([input])[0] }
        return match
    }

    func confirm(_ asset: Asset) async throws -> Bool {
        guard !changes.isInvalid(asset.id) else { return false }
        let current = try await reviewAsset(asset)
        if current == asset {
            do {
                try undatedChecks[asset.id]?.check()
                return true
            } catch is StaleAsset {
                // Same visible metadata cannot prove stability without a version.
            }
        }
        invalidatePublished(asset, current: current)
        return false
    }

    func alternative(for file: SourceFile, content: ContentID, candidate: Candidate?) -> Match? {
        if let exact = exactMatch(file, content: content) { return exact }
        guard let candidate else { return nil }
        if let winner = photoMatches([candidate])[0].winner { return Match(target: winner.id, reason: .visual) }
        if file.kind == .video, let video = videoTarget(candidate) { return Match(target: video, reason: .sameVideo) }
        return nil
    }

    func originalMatch(_ input: Candidate) -> OriginalMatch {
        if let match = exactMatch(input.file, content: input.analysis.content) { return .identical(match) }
        if let content = input.analysis.content, affectedFiles.contains(content) { return .missingEvidence }
        if input.file.kind == .video && failedVideoNames.contains(input.file.name) { return .missingEvidence }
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
                if changes.isInvalid(asset.id) || signature(asset, part) != nil { continue }
                report(current, total)
                do { try await loadContent(asset, part) }
                catch is StaleAsset {
                    if presence(of: asset.id) == .present { changes.hold(id) }
                } catch {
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
        var pending = [Asset]()
        var status = RoundResult()
        status.total = catalog.count
        for asset in catalog {
            try check()
            let item = try AssetAnalysis(asset, store: store)
            if item.pending.isEmpty {
                if item.lazyVideo && asset.revision == nil {
                    undatedChecks[asset.id] = UndatedReview([asset], library: library)
                }
                publish(item)
                status.checked += 1
            } else {
                pending.append(asset)
            }
        }
        if !pending.isEmpty { report(status) }
        for asset in pending {
            try check()
            try await inspect(asset, status: &status)
            status.checked += 1
            report(status)
        }
        try edits.index(catalog.compactMap { currentAsset($0.id) }, store: store)
        try await restoreRelationships(status: &status)
        status.libraryChanges = changes.summary
        return status
    }

    private func inspect(_ listed: Asset, status: inout RoundResult) async throws {
        var item = try AssetAnalysis(listed, store: store)
        var discarded: AssetAnalysis?
        while true {
            let observed = UndatedReview([item.asset], library: library)
            do {
                for part in item.pending {
                    do { try await item.read(part, using: self) }
                    catch let change as StaleAsset { throw change }
                    catch {
                        try SyncInterrupted.propagate(error)
                        let name = item.asset.name
                        item.failures.append((part, Issue(stage: .library, path: name.isEmpty ? listed.id : name, error: error)))
                    }
                }
                try observed?.check()
                undatedChecks[item.asset.id] = observed
                publish(item)
                if discarded != nil { changes.refreshed() }
                if !item.failures.isEmpty { status.recordLibraryIssues(item.failures.map(\.1)) }
                return
            } catch is StaleAsset {
                if !item.failures.isEmpty { status.recordLibraryIssues(item.failures.map(\.1)) }
                let current = try await reviewAsset(item.asset)
                if let current, current != listed, discarded == nil {
                    discarded = item
                    item = try AssetAnalysis(current, store: store)
                    continue
                }
                assets[listed.id] = current ?? item.asset
                changes.invalidate(item.asset, current: current)
                if let discarded { holdEvidence(discarded) }
                holdEvidence(item)
                return
            }
        }
    }

    private func publish(_ item: AssetAnalysis) {
        let asset = item.asset
        assets[asset.id] = asset
        if asset.parts.contains(.motion) {
            if let id = item.motion { remember(id, kind: .video, asset: asset, part: .motion) }
            else { movies.queue(asset, .motion) }
        }
        if let id = item.original.content { remember(id, kind: asset.kind, asset: asset) }
        if let info = item.original.info {
            rememberIdentity(asset, info)
            if asset.kind == .video { videos[asset.name, default: []].append((asset.id, info)) }
        }
        if item.lazyVideo { longVideos[asset.name, default: []].append(asset) }
        if asset.kind == .video, item.original.content == nil, item.failures.isEmpty {
            movies.queue(asset, .original)
        }
        if item.original.visualReady, let fp = item.original.previous {
            appendPhoto(fp, asset: asset, part: .original)
        }
        if item.edit.visualReady, let fp = item.edit.previous {
            appendPhoto(fp, asset: asset, part: .edit)
        }
        guard !item.failures.isEmpty else { return }
        failedAssets.insert(asset.id)
        if item.failures.contains(where: { $0.0 == .original }) {
            if item.original.content == nil { unavailable[asset.kind, default: []].insert(asset.resourceSizes[.original]) }
            missing.insert(asset.id)
            if asset.live && item.original.info?.liveID == nil { hasUnknownNative = true }
            if asset.kind == .video { failedVideoNames.insert(asset.name) }
        }
    }

    // Current catalog membership is the only deletion signal. Failed reads
    // never turn a still-present asset into a missing one.
    private func restoreRelationships(status: inout RoundResult) async throws {
        let snapshots = try store.linkedAssets()
        for (id, snapshot) in snapshots {
            try check()
            if changes.isInvalid(id) {
                if let saved = try store.representative(id) {
                    changes.hold(saved.content)
                    changes.hold(saved.motion)
                    changes.holdPair(saved.identity)
                    for print in [saved.original, saved.edit] {
                        if let fp = print?.fingerprint {
                            photos.append(fp, id: id, edited: snapshot.edited, bytes: saved.bytes)
                        }
                    }
                }
                continue
            }
            if let current = assets[id] {
                if current != snapshot, !failedAssets.contains(id), current.revision != nil, current.kind == .photo || signature(current, .original) != nil {
                    try store.transaction {
                        try store.saveLinkedAsset(current)
                        try store.rememberRepresentative(current)
                    }
                }
                continue
            }
            archived[id] = snapshot
            guard let picture = try store.representative(id) else { continue }
            if let content = picture.content {
                originals[snapshot.kind, default: [:]][content, default: []].insert(id)
                if snapshot.kind == .photo {
                    exactPhotos.insert(content, asset: nil, part: .original)
                } else {
                    movies.record(content, history: picture.movie)
                }
            }
            if let info = picture.movie, !snapshot.name.isEmpty {
                videos[snapshot.name, default: []].append((id, info))
            }
            if let fp = picture.original?.fingerprint {
                photos.append(fp, id: id, edited: snapshot.edited, bytes: picture.bytes, present: false)
            }
            if let fp = picture.edit?.fingerprint {
                photos.append(fp, id: id, edited: true, bytes: picture.bytes, present: false, original: false)
            }
        }
        for link in try store.links() {
            try check()
            var verified = link
            if link.content == nil && link.basis == .imported && link.target == link.matchedID {
                do {
                    if let id = try await recoverContent(link) {
                        verified = FileLink(path: link.path, stamp: link.stamp, target: link.target, role: link.role,
                                            basis: .imported, content: id, identity: link.identity)
                    }
                } catch is StaleAsset {
                    if let target = assets[link.target] { try await invalidate(target) }
                    changes.deferDecision()
                } catch {
                    try SyncInterrupted.propagate(error)
                    status.addIssues([Issue(stage: .library, path: assets[link.target]?.name ?? "", error: error)])
                }
            }
            let active = assets[link.target]
            if changes.isInvalid(link.target) {
                changes.hold(verified.content)
                changes.holdPair(verified.identity)
            }
            if let content = verified.content, failedAssets.contains(link.target) {
                affectedFiles.insert(content)
            }
            let reuseName = active?.revision != nil && active == snapshots[link.target] && !failedAssets.contains(link.target) && !changes.isInvalid(link.target)
            associated.add(verified, active: active != nil, reuseName: reuseName)
            if let content = verified.content {
                if link.role == .still {
                    if assets[link.target] == nil || link.basis == .imported || link.matchedID != link.target {
                        exactPhotos.insert(content, asset: nil, part: .original)
                    }
                } else if link.role == .video || link.role == .motion {
                    // Keep alias hashes in the length prefilter, never treat
                    // a paired motion as an ordinary movie based on its length.
                    if assets[link.target] == nil || link.basis == .imported ||
                        link.matchedID != link.target || link.basis == .sameVideo {
                        let info = link.role == .video ? try store.cached(link.path, part: .original, version: link.stamp).info : nil
                        movies.record(content, history: info)
                        if let info, link.basis == .imported, link.target == link.matchedID {
                            let name = (link.path as NSString).lastPathComponent
                            if assets[link.target]?.name != name {
                                videos[name, default: []].append((link.target, info))
                            }
                        }
                    }
                }
            }
        }
    }

    private func recoverContent(_ link: FileLink) async throws -> ContentID? {
        guard let target = currentAsset(link.target), !missing.contains(target.id),
              let content = try store.cached(link.path, part: .original, version: link.stamp).content else { return nil }
        let part: Part = link.role == .motion ? .motion : .original
        if signature(target, part) == nil { try await loadContent(target, part) }
        guard signature(target, part) == content else { return nil }
        try undatedChecks[target.id]?.check()
        try store.transaction {
            try store.confirmContent(link.path, version: link.stamp)
            try store.saveLinkedAsset(target)
            try store.rememberRepresentative(target)
        }
        return content
    }

    func record(_ links: [FileLink], target: String) throws {
        guard !links.isEmpty else { return }
        let current = currentAsset(target)
        let changed = links.filter { !associated.contains($0) }
        if changed.isEmpty { return }
        try store.transaction {
            for link in changed { try store.saveLink(link) }
            if let current {
                try store.saveLinkedAsset(current)
                try store.rememberRepresentative(current, fallback: undatedPrints[target]?[.original],
                                                 rendered: undatedPrints[target]?[.edit],
                                                 content: signature(current, .original))
            }
        }
        for link in changed {
            let nameAlias = link.basis == .sameVideo && current?.revision != nil
            associated.add(link, active: current != nil, reuseName: nameAlias)
            if nameAlias, let content = link.content {
                let info = try store.cached(link.path, part: .original, version: link.stamp).info
                movies.record(content, history: info)
            }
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
        if asset.revision == nil { undatedPrints[asset.id, default: [:]][part] = fp }
        let bytes = signature(asset, .original)?.byteCount ?? asset.resourceSizes[.original] ?? 0
        photos.append(fp, id: asset.id, edited: asset.edited, bytes: bytes, original: part == .original)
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
            groups[identity, default: []].append(asset)
        } else if asset.live {
            hasUnknownNative = true
        }
    }

    func members(of identity: String) -> [Asset] {
        groups[identity, default: []].filter { !changes.isInvalid($0.id) }
    }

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
                if changes.isInvalid(asset.id) { continue }
                var item = try AssetAnalysis(asset, store: store)
                do {
                    try await item.read(.original, using: self)
                    if let content = item.original.content { remember(content, kind: .video, asset: asset) }
                    if let info = item.original.info {
                        rememberIdentity(asset, info)
                        videos[asset.name, default: []].append((asset.id, info))
                    }
                } catch is StaleAsset {
                    try await invalidate(asset)
                    changes.holdVideo(name)
                    holdEvidence(item)
                } catch {
                    try SyncInterrupted.propagate(error)
                    failedVideoNames.insert(name)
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
            if let fp = analysis.print { photos.append(fp, id: asset.id, edited: asset.edited, bytes: analysis.content?.byteCount ?? 0) }
            if asset.kind == .video {
                videos[asset.name, default: []].append((asset.id, analysis.info))
                if let sourceName, sourceName != asset.name {
                    videos[sourceName, default: []].append((asset.id, analysis.info))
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
        try store.rememberRepresentative(asset, fallback: analysis.print)
    }

    func editedTarget(_ input: EditedInput) async throws -> Asset? {
        try await edits.target(input, read: editedContent)
    }

    private func editedContent(_ asset: Asset, _ part: Part) async throws -> ContentID {
        let saved = try store.cached(asset.key, part: part, version: asset.revision)
        if let content = saved.content { return content }
        return try await demandContent(asset, part)
    }

    func videoTarget(_ input: Candidate) -> String? {
        let ids = videos[input.file.name, default: []].filter { !changes.isInvalid($0.id) && Matching.sameVideo($0.info, input.info) }.map(\.id)
        if let prior = associated.previous(input.file), ids.contains(prior.target) { return prior.target }
        return ids.min()
    }

    func photoMatches(_ inputs: [Candidate]) -> [PhotoMatch] {
        var result = Array(repeating: PhotoMatch(), count: inputs.count)
        let indices = inputs.indices.filter { inputs[$0].analysis.print?.vector.count == 1024 }
        for offset in stride(from: 0, to: indices.count, by: 8) {
            let batch = indices.dropFirst(offset).prefix(8)
            let matches = photos.search(batch.compactMap { inputs[$0].analysis.print }, bytes: batch.map { inputs[$0].file.byteCount },
                                        preferred: batch.map { associated.previous(inputs[$0].file)?.target },
                                        invalid: changes.isInvalid)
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

final class PhotoMatrix {
    private final class Block {
        var values: [Float] = []
        var references = [PhotoReference]()
        init() { values.reserveCapacity(2048 * 1024) }
    }
    private var blocks = [Block]()

    func append(_ fp: Fingerprint, id: String, edited: Bool, bytes: Int, present: Bool = true, original: Bool = true) {
        guard fp.vector.count == 1024 else { return }
        if blocks.isEmpty || blocks.last?.references.count == 2048 { blocks.append(Block()) }
        let block = blocks[blocks.count - 1]
        block.values.append(contentsOf: fp.vector)
        block.references.append(PhotoReference(id: id, quality: PhotoQuality(fp, edited: edited, bytes: bytes),
                                               present: present, original: original))
    }

    // Each score must pass both dimension checks on that same reference.
    func search(_ queries: [Fingerprint], bytes: [Int], preferred: [String?] = [],
                invalid: (String) -> Bool = { _ in false }) -> [PhotoMatch] {
        var columns = [Float](repeating: 0, count: queries.count * 1024)
        vDSP_mtrans(queries.flatMap(\.vector), 1, &columns, 1, 1024, vDSP_Length(queries.count))
        var matches = queries.indices.map { PhotoMatch(preferred: preferred.isEmpty ? nil : preferred[$0]) }
        var scores = [Float](repeating: 0, count: queries.count * 2048)
        for block in blocks {
            let count = block.references.count
            vDSP_mmul(block.values, 1, columns, 1, &scores, 1,
                      vDSP_Length(count), vDSP_Length(queries.count), 1024)
            for i in queries.indices {
                let source = PhotoQuality(queries[i], bytes: bytes[i])
                for j in 0..<count {
                    let score = scores[j * queries.count + i]
                    guard score >= Matching.threshold else { continue }
                    let ref = block.references[j]
                    if invalid(ref.id) {
                        if ref.quality.size.covers(source.size, score: score) { matches[i].deferred = true }
                    } else {
                        matches[i].consider(ref, source: source, score: score)
                    }
                }
            }
        }
        return matches
    }
}
