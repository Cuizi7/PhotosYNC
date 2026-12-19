import Foundation

private struct PairGroup {
    let id: String
    let inputs: [Candidate]
    var complete: Bool { inputs.contains { $0.file.kind == .photo } && inputs.contains { $0.file.kind == .video } }
}

struct CleanupSummary {
    var cleanup: [CleanupGroup] = []
    var issues: [Issue] = []
}
enum SyncInterrupted: Error {
    case uncertain, libraryChanged(Issue?)

    static func propagate(_ error: Error) throws {
        if error is SyncInterrupted || error is StorageError || error is CancellationError || error is LibraryUnavailable { throw error }
    }
}

// One instance owns all pending decisions for a single sync round.
final class LivePhoto {
    private let index: LibraryIndex
    private let writer: LibraryWriter
    private let analyzer: SourceAnalyzer
    private let sourceOrder: [String: Int]
    private let onSkip: ([Candidate], SkipReason) throws -> Void
    private var held = Set<String>()
    private var loose = [String: [PairGroup]]()
    private var waiting = [String: [PairGroup]]()

    init(index: LibraryIndex, writer: LibraryWriter, analyzer: SourceAnalyzer,
         sourceOrder: [String: Int], onSkip: @escaping ([Candidate], SkipReason) throws -> Void) {
        self.index = index
        self.writer = writer
        self.analyzer = analyzer
        self.sourceOrder = sourceOrder
        self.onSkip = onSkip
    }

    func hold(_ identities: Set<String>) { held.formUnion(identities) }
    func hold(_ id: String?) { if let id { held.insert(id) } }

    func canProcess(_ input: Candidate, stopped: Bool) -> Bool {
        guard let id = input.info.liveID else { return !stopped }
        if stopped { held.insert(id) }
        return !held.contains(id)
    }

    private var verification: LivePhotoVerification { LivePhotoVerification(index: index) }

    // Reconcile only this pair against the complete catalog. A restore must
    // bring back the same native asset and identity, with fresh verification.
    private func history(_ id: String) throws -> PairRecord? {
        guard var record = try index.store.pair(id) else { return nil }
        if record.status == .deleted {
            guard index.members(of: id).contains(where: { $0.id == record.target && $0.live }) else { return record }
            record.invalidateVerification()
        } else {
            guard index.assets[record.target] == nil else { return record }
            record.status = .deleted
        }
        try index.store.save(record)
        return record
    }

    // Return just the inputs which still need ordinary photo or video handling.
    func accept(_ inputs: [Candidate]) async throws -> [Candidate] {
        guard let id = inputs.first?.info.liveID else { return inputs }
        let group = PairGroup(id: id, inputs: inputs)
        if !group.complete && index.edits.mayMatchHalf(id, inputs: inputs) {
            loose[id, default: []].append(group)
            return []
        }
        return try await resolve(group)
    }

    private func resolve(_ group: PairGroup) async throws -> [Candidate] {
        let id = group.id
        let inputs = group.inputs
        let known = try history(id)
        if known?.status == .deleted {
            try onSkip(inputs, .removedLive)
            return []
        }
        let members = index.members(of: id)
        let native = members.filter(\.live)
        if native.isEmpty && Set(inputs.map(\.info.kind) + members.map(\.kind)).count < 2 { return inputs }
        guard !index.hasUnknownNative else {
            throw Issue(stage: .verify, file: inputs[0].file,
                        error: SyncProblem("等待核对已有实况照片", code: .unverified))
        }
        func conflict() -> Issue { pairConflict([group], "实况照片的版本或原件存在冲突") }
        guard !native.isEmpty || known == nil else { throw conflict() }
        do {
            if case let .covered(remaining) = try await match(group, among: native) { return remaining }
            if let target = native.first, native.count == 1, !group.complete {
                guard target.inUserLibrary, !target.protected, known == nil || known?.target == target.id,
                      try await reuse(target, id: id, inputs: inputs, known: known) else { throw conflict() }
            } else if members.isEmpty {
                try await create(id, inputs, [])
            } else {
                waiting[id, default: []].append(group)
            }
            return []
        } catch is StaleAsset {
            held.insert(id)
            return []
        } catch let issue as Issue {
            if issue.stage == .read || issue.stage == .library { held.insert(id) }
            throw issue
        } catch {
            try SyncInterrupted.propagate(error)
            guard let target = native.first else { throw error }
            throw Issue(stage: .verify, path: native.count == 1 ? target.name : id, error: error)
        }
    }

    private enum Match {
        case unmatched
        case covered(remaining: [Candidate])
    }

    // A match must cover both halves on one target. A different still sharing
    // the same identifier still needs its own ordinary decision.
    private func match(_ group: PairGroup, among natives: [Asset]) async throws -> Match {
        let inputs = group.inputs
        if !natives.isEmpty, try await exactTarget(inputs, among: natives) {
            try await skipVerified(inputs, reason: .original)
            return .covered(remaining: [])
        }
        guard group.complete, index.edits.hasLive(group.id) else { return .unmatched }
        let stills = inputs.filter { $0.file.kind == .photo }
        let movies = inputs.filter { $0.file.kind == .video }
        guard movies.count == 1, let movie = movies.first,
              let photo = representativeStill(stills)?.analysis.content else { return .unmatched }
        let motion: ContentID
        if let saved = movie.analysis.content { motion = saved }
        else { motion = try await content(of: movie.file) }
        guard try await matchesEdit(group.id, photo: photo, motion: motion) else { return .unmatched }
        // The other stills also carry analysis from before the playback check.
        try await validateSources(inputs)
        try onSkip(stills.filter { $0.analysis.content == photo } + [movie], .edited)
        return .covered(remaining: stills.filter { $0.analysis.content != photo })
    }

    private func matchesEdit(_ id: String, photo: ContentID, motion: ContentID,
                             originals: [Asset] = []) async throws -> Bool {
        guard try await index.matchesEdit(.live(identity: id, photo: photo, motion: motion)) else { return false }
        for original in originals {
            try await index.requireCurrent(original)
        }
        return true
    }

    // After a slow library check, validate the whole group before recording
    // even the first skip. Visual copies must never acquire exact evidence.
    private func validateSources(_ inputs: [Candidate]) async throws {
        for input in inputs {
            try index.check()
            try await read(input.file, writer.reads.validate)
        }
        try index.check()
    }

    private func skipVerified(_ inputs: [Candidate], reason: SkipReason,
                              visualCopies: [Candidate] = []) async throws {
        try await validateSources(inputs + visualCopies)
        if !inputs.isEmpty { try onSkip(inputs, reason) }
        if !visualCopies.isEmpty { try onSkip(visualCopies, .visual) }
    }

    private func exactTarget(_ inputs: [Candidate], among natives: [Asset]) async throws -> Bool {
        let photos = inputs.filter { $0.file.kind == .photo }
        let movies = inputs.filter { $0.file.kind == .video }
        guard let still = photos.first?.analysis.content, movies.count <= 1,
              photos.allSatisfy({ $0.analysis.content == still }) else { return false }
        var motion = movies.first?.analysis.content
        for target in natives where target.inUserLibrary && !target.protected {
            guard index.signature(target, .original) == still else { continue }
            let observed = UndatedReview([target], library: index.library)
            if observed != nil {
                try await index.loadContent(target, .original)
                guard index.signature(target, .original) == still else { continue }
            }
            if let movie = movies.first {
                if let size = target.resourceSizes[.motion], size != movie.file.byteCount { continue }
                if motion == nil { motion = try await content(of: movie.file) }
                if observed != nil || index.signature(target, .motion) == nil {
                    try await index.loadContent(target, .motion)
                }
                guard index.signature(target, .motion) == motion else { continue }
            }
            try index.check()
            guard try await index.library.playable(target) else {
                throw SyncProblem("等待确认已有实况照片可播放", code: .unverified)
            }
            try await index.requireCurrent(target)
            try observed?.check()
            try index.check()
            return true
        }
        return false
    }

    private func precedes(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        let a = sourceOrder[lhs.file.sourceID] ?? Int.max
        let b = sourceOrder[rhs.file.sourceID] ?? Int.max
        return a != b ? a < b : lhs.file.relativePath < rhs.file.relativePath
    }

    private func representativeStill(_ photos: [Candidate]) -> Candidate? {
        guard photos.count > 1 else { return photos.first }
        let ordered = photos.sorted { lhs, rhs in
            if let left = lhs.analysis.print, let right = rhs.analysis.print {
                let l = PhotoQuality(left, bytes: lhs.file.byteCount)
                let r = PhotoQuality(right, bytes: rhs.file.byteCount)
                if l != r { return l > r }
            }
            return precedes(lhs, rhs)
        }
        return ordered.first { candidate in
            guard let fp = candidate.analysis.print else { return false }
            return photos.allSatisfy { other in
                guard let source = other.analysis.print else { return false }
                return Matching.covers(fp, source: source)
            }
        }
    }

    // Verification mixes Photos resources with source files. Keep the owner of a
    // failed source read even when the rest of the pair is reviewed later.
    private func read<T>(_ file: SourceFile, _ operation: (SourceFile) async throws -> T) async throws -> T {
        do { return try await operation(file) }
        catch let issue as Issue { throw issue }
        catch {
            try SyncInterrupted.propagate(error)
            throw Issue(stage: .read, file: file, error: error)
        }
    }

    private func content(of file: SourceFile) async throws -> ContentID {
        try await read(file) { try await analyzer.content(of: $0, input: Resource($0.url)) }
    }

    private func reuse(_ target: Asset, id: String, inputs: [Candidate], known: PairRecord?,
                       verified: LiveVersion? = nil) async throws -> Bool {
        var record = known ?? PairRecord(identity: id, target: target.id, members: [], audio: false, status: .verify)
        let sameRevision = target.revision != nil && record.revisions[target.id] == target.revision
        if !sameRevision { record.invalidateVerification() }
        let fp = try verified?.print ?? index.originalPrint(of: target)
        var exact = [Candidate](), visual = [Candidate]()
        for input in inputs {
            try index.check()
            if record.covered[input.file.fileKey] == input.file.stamp {
                exact.append(input)
                continue
            }
            if input.info.kind == .photo, let fp, let source = input.analysis.print,
               Matching.covers(fp, source: source) {
                visual.append(input)
                continue
            }
            let part: Part = input.info.kind == .photo ? .original : .motion
            let original = try await index.resource(target, part: part)
            guard try await matches(input.file, original) else { return false }
            record.covered[input.file.fileKey] = input.file.stamp
            exact.append(input)
        }
        record.audio = record.audio || inputs.contains(where: { $0.info.hasAudio })
        // Persist the revision with the exact byte comparison, before finish()
        // can be interrupted. An older record without a version proves nothing.
        record.revisions[target.id] = target.revision
        if verified == nil && !visual.isEmpty && (!sameRevision || record.candidateIDs == nil) {
            record.audio = try await verification.verifyTarget(id, target, audio: record.audio).audio
            // Target playback and original coverage of individual old assets
            // have independent lifetimes. Recheck any siblings in finish().
            if index.members(of: id).allSatisfy(\.live) {
                record.candidateIDs = []
                record.protectedIDs = []
                record.status = .complete
            }
        }
        try index.check()
        try await index.requireCurrent(target)
        try index.check()
        try await skipVerified(exact, reason: .live, visualCopies: visual)
        if record != known { try index.store.save(record) }
        return true
    }

    private func pairConflict(_ groups: [PairGroup], _ reason: String) -> Issue {
        let file = groups.count == 1 ? groups.first?.inputs.first?.file : nil
        return Issue(stage: .verify, path: file?.fileKey ?? groups.first?.id ?? "实况照片", reason: reason,
                     code: .pairConflict, sourceID: file?.sourceID)
    }

    // Keep each movie attached to its own directory's representative still.
    private func winningPair(_ groups: [PairGroup], over current: LiveVersion?) throws -> [Candidate]? {
        let reason = "实况照片的版本或原件存在冲突"
        let conflict = pairConflict(groups, reason)
        var pairs = [(photo: Candidate, movie: Candidate, fp: Fingerprint, quality: PhotoQuality)]()
        for group in groups {
            let movies = group.inputs.filter { $0.info.kind == .video }
            guard let movie = movies.first else { continue }
            guard movies.count == 1,
                  let photo = representativeStill(group.inputs.filter { $0.info.kind == .photo }),
                  let fp = photo.analysis.print else { throw pairConflict([group], reason) }
            pairs.append((photo, movie, fp, PhotoQuality(fp, bytes: photo.file.byteCount + movie.file.byteCount)))
        }
        guard let winner = pairs.sorted(by: {
            $0.quality != $1.quality ? $0.quality > $1.quality : precedes($0.photo, $1.photo)
        }).first else { throw conflict }
        let chooseSource: Bool
        let retained: Fingerprint
        if let current {
            guard let fp = current.print, let detail = current.detail else { throw conflict }
            chooseSource = winner.quality > detail.quality(edited: current.asset.edited)
            if chooseSource && !Matching.covers(winner.fp, source: fp) { throw conflict }
            retained = chooseSource ? winner.fp : fp
        } else {
            chooseSource = true
            retained = winner.fp
        }
        for group in groups {
            for photo in group.inputs where photo.info.kind == .photo {
                guard let fp = photo.analysis.print, Matching.covers(retained, source: fp) else { throw conflict }
            }
        }
        return chooseSource ? [winner.photo, winner.movie] : nil
    }

    private func skipPairedCopies(_ copies: [Candidate]) async throws {
        try await skipVerified(copies.filter { $0.info.kind == .video }, reason: .live,
                               visualCopies: copies.filter { $0.info.kind == .photo })
    }

    private func natives(_ id: String) -> [Asset] {
        index.members(of: id).filter(\.live).sorted { $0.id < $1.id }
    }

    private func compareSources(_ id: String, _ groups: [PairGroup], _ selection: LiveSelection,
                                known: PairRecord?) async throws -> LiveSelection {
        let sources = groups.flatMap(\.inputs)
        let best = selection.best
        guard groups.contains(where: \.complete) else {
            let prior = known?.target == best.asset.id ? known : nil
            if try await !reuse(best.asset, id: id, inputs: sources, known: prior, verified: best) {
                throw pairConflict(groups, "独立来源与保留的实况原件不匹配")
            }
            return selection
        }
        let winner = try winningPair(groups, over: best)
        try selection.snapshot.checkChanges()
        try index.check()
        try await index.requireCurrent(best.asset)
        guard let winner else {
            try await skipPairedCopies(sources)
            return selection
        }
        try await create(id, winner, [], replacing: selection.snapshot)
        let record = try index.store.pair(id)
        let targets = natives(id).map { selection.snapshot.assets[$0.id] ?? $0 }
        let updated = try await verification.select(id, targets, record, visual: true)
        guard updated.best.asset.id == record?.target else { throw SyncProblem("等待确认新建的实况照片") }
        try await skipPairedCopies(sources.filter { source in !winner.contains { $0.file == source.file } })
        return updated
    }

    private func review(_ id: String, _ groups: [PairGroup], _ listedSingles: [Asset],
                        issues: inout [Issue]) async throws -> CleanupGroup? {
        var record = try history(id)
        if record?.status == .deleted { return nil }
        let complete = groups.filter(\.complete)
        let sources = groups.flatMap(\.inputs)
        var targets = natives(id)
        let hadNative = !targets.isEmpty
        if !hadNative && record == nil && Set(listedSingles.map(\.kind) + sources.map(\.info.kind)).count < 2 {
            return nil
        }
        var singles = [Asset]()
        for listed in listedSingles {
            guard let current = try await index.reviewAsset(listed) else { continue }
            guard !current.live, current.kind == listed.kind else { throw StaleAsset() }
            singles.append(current)
        }
        var copies = [Candidate]()
        if !hadNative && record == nil {
            guard Set(singles.map(\.kind) + sources.map(\.info.kind)).count == 2 else { return nil }
            guard !index.hasUnknownNative else { throw SyncProblem("等待核对已有实况照片", code: .unverified) }
            if let first = complete.first {
                // Complete sources do not need to borrow a byte-identical still from Photos.
                let inputs = complete.count == 1 ? first.inputs : try winningPair(complete, over: nil) ?? []
                try await create(id, inputs, [])
                copies = complete.flatMap(\.inputs).filter { source in !inputs.contains { $0.file == source.file } }
            } else if case .matchedEdit = try await create(id, sources, singles) { return nil }
            record = try index.store.pair(id)
            targets = natives(id)
        }
        guard targets.count > 1 || !sources.isEmpty || !singles.isEmpty || record?.status == .verify else { return nil }
        guard !index.hasUnknownNative, record == nil || targets.contains(where: { $0.id == record?.target }) else {
            throw SyncProblem("无法确认已有的实况照片", code: .unverified)
        }
        let initialEdits = record?.replacedEdits
        var excluded = try await verification.exclusions(singles, replacedEdits: initialEdits, issues: &issues)
        let visual = (hadNative && !complete.isEmpty) || singles.contains {
            $0.kind == .photo && !$0.extraMotion && !excluded.contains($0)
        }
        var selection = try await verification.select(id, targets, record, visual: visual)
        try await skipPairedCopies(copies)

        // Only whole pairs compete on image quality. Each loose input must stand on its own.
        var comparisons = [[PairGroup]]()
        if hadNative && !complete.isEmpty { comparisons.append(complete) }
        if hadNative || !complete.isEmpty {
            for group in groups where !group.complete { comparisons.append([group]) }
        }
        for comparison in comparisons {
            do {
                selection = try await compareSources(id, comparison, selection, known: record)
                record = try index.store.pair(id)
            } catch let issue as Issue where issue.code == .pairConflict {
                issues.append(issue)
            }
        }
        if initialEdits != record?.replacedEdits {
            excluded = try await verification.exclusions(singles, replacedEdits: record?.replacedEdits, issues: &issues)
        }
        return try await verification.review(id, selection, singles, record, singlesExcluded: excluded, issues: &issues)
    }

    private func finishLoose(stopped: (SourceFile) -> Bool, importSingles: ([Candidate]) async throws -> Void,
                             onReadFailure: (Issue) async throws -> Void, issues: inout [Issue]) async throws {
        for id in loose.keys.sorted() where !held.contains(id) {
            try index.check()
            guard let groups = loose[id] else { continue }
            let inputs = groups.flatMap(\.inputs)
            let combined = PairGroup(id: id, inputs: inputs)
            if inputs.contains(where: { stopped($0.file) }) {
                held.insert(id)
                continue
            }
            do {
                // Cross-directory matches are allowed only for two unique halves.
                if inputs.count == 2, combined.complete, !index.hasUnknownNative,
                   try history(id)?.status != .deleted,
                   case .covered = try await match(combined, among: natives(id)) { continue }

                // Each single gets its own decision. Publish the first save before
                // resolving the second half, which may now complete a Live Photo.
                for group in groups {
                    try index.check()
                    if held.contains(id) { break }
                    do {
                        let singles = try await resolve(group)
                        if !singles.isEmpty { try await importSingles(singles) }
                    } catch let issue as Issue where issue.code == .pairConflict {
                        issues.append(issue)
                    }
                }
            } catch is StaleAsset {
                held.insert(id)
            } catch {
                try SyncInterrupted.propagate(error)
                held.insert(id)
                let issue = error as? Issue ?? Issue(stage: .verify, path: id, error: error)
                if issue.stage == .read { try await onReadFailure(issue) }
                else { issues.append(issue) }
            }
        }
        loose.removeAll()
    }

    func finish(stopped: (SourceFile) -> Bool, importSingles: ([Candidate]) async throws -> Void,
                onReadFailure: (Issue) async throws -> Void) async throws -> CleanupSummary {
        var result = CleanupSummary()
        try await finishLoose(stopped: stopped, importSingles: importSingles,
                              onReadFailure: onReadFailure, issues: &result.issues)
        let ids = Set(index.groups.keys).union(waiting.keys)
        for identity in ids.sorted() where !held.contains(identity) {
            try index.check()
            let singles = index.members(of: identity).filter { !$0.live }
            let sources = waiting[identity] ?? []
            if sources.contains(where: { $0.inputs.contains { stopped($0.file) } }) { continue }
            do {
                if let group = try await review(identity, sources, singles, issues: &result.issues) {
                    result.cleanup.append(group)
                }
            } catch is StaleAsset {
                continue
            } catch let issue as Issue where issue.stage == .read {
                try await onReadFailure(issue)
            } catch let issue as Issue {
                result.issues.append(issue)
            } catch {
                try SyncInterrupted.propagate(error)
                if let problem = error as? SyncProblem, problem.code == .pairConflict, !sources.isEmpty {
                    result.issues.append(pairConflict(sources, problem.localizedDescription))
                } else {
                    let path = singles.first?.name ?? natives(identity).first?.name ?? identity
                    result.issues.append(Issue(stage: .verify, path: path, error: error))
                }
            }
        }
        return result
    }

    private func matches(_ file: SourceFile, _ original: Resource) async throws -> Bool {
        try await read(file) { source in
            try await writer.reads.perform(source, for: .comparison) { [allowed = index.allowed] progress in
                try Resource(source.url).hasSameBytes(as: original, allowed: allowed, progressed: progress)
            }
        }
    }

    private func component(kind: MediaKind, inputs: [Candidate], old: [Asset]) async throws -> (Resource, MediaInfo) {
        try index.check()
        let files = inputs.filter { $0.info.kind == kind }
        let originals = old.filter { $0.kind == kind }
        guard files.count <= 1 else { throw SyncProblem("同一实况照片存在多个版本", code: .pairConflict) }
        if originals.count > 1 {
            throw Issue(stage: .verify, path: originals[0].name, reason: "图库中同一实况照片存在多个版本", code: .pairConflict)
        }
        if let asset = originals.first {
            let resource = try await index.resource(asset, part: .original)
            if let input = files.first, try await !matches(input.file, resource) {
                throw SyncProblem("来源和图库的同一配对资源内容不同", code: .pairConflict)
            }
            return (resource, try await Media.inspect(resource.url, kind: kind, native: true))
        }
        guard let file = files.first else { throw SyncProblem("配对缺少原件") }
        return (Resource(file.file.url), file.info)
    }

    private enum Creation { case saved, matchedEdit }

    @discardableResult
    private func create(_ id: String, _ sources: [Candidate], _ old: [Asset],
                        replacing: NativeSnapshot? = nil) async throws -> Creation {
        let photos = sources.filter { $0.info.kind == .photo }
        let videos = sources.filter { $0.info.kind == .video }
        guard videos.count <= 1 else { throw SyncProblem("同一配对有多个视频", code: .pairConflict) }
        let representative = representativeStill(photos)
        guard photos.isEmpty || representative != nil else { throw SyncProblem("同一配对的照片无法由一张完整覆盖", code: .pairConflict) }
        let inputs = [representative].compactMap { $0 } + videos
        let copies = photos.filter { $0.file != representative?.file }
        let (photo, still) = try await component(kind: .photo, inputs: inputs, old: old)
        let (video, motion) = try await component(kind: .video, inputs: inputs, old: old)
        guard still.liveID == id, motion.liveID == id else { throw SyncProblem("配对资源的标识已变化") }
        try index.check()
        // A refreshed single may have different bytes under the same asset ID.
        // Compute from the local resources when the indexed version no longer matches.
        let oldPhoto = old.first { $0.kind == .photo }
        let oldMovie = old.first { $0.kind == .video }
        func componentID(_ input: Candidate?, original: Asset?, resource: Resource) async throws -> ContentID {
            if let id = input?.analysis.content { return id }
            if let input { return try await content(of: input.file) }
            if let original, original.revision != nil, let id = index.signature(original, .original) { return id }
            return try resource.contentID()
        }
        let stillContent = try await componentID(representative, original: oldPhoto, resource: photo)
        let movieContent = try await componentID(videos.first, original: oldMovie, resource: video)
        try index.check()
        // For completion using existing singles, compare the actual two resources.
        // Both components have already been checked against any inputs supplied.
        if !old.isEmpty, index.edits.hasLive(id),
           try await matchesEdit(id, photo: stillContent, motion: movieContent, originals: old) {
            try await skipVerified(inputs, reason: .edited, visualCopies: copies)
            return .matchedEdit
        }
        let members = index.members(of: id).map { replacing?.assets[$0.id] ?? $0 }
        let edited = members.filter { $0.edited && $0.kind == .photo }.map(\.id)
        let upload = Import(files: inputs.map(\.file), photo: photo, video: video, previous: old,
                            identity: id, audio: motion.hasAudio, replacing: replacing,
                            replacedEdits: representative == nil || edited.isEmpty ? nil : edited)
        let target = try await writer.create(upload, allowed: index.allowed)
        var analysis = Analysis(info: still, print: representative?.analysis.print, content: stillContent)
        if representative == nil, let oldPhoto {
            analysis.print = try index.originalPrint(of: oldPhoto)
        }
        try index.register(target, analysis: analysis, motion: movieContent, motionSize: videos.first?.file.byteCount)
        try await skipVerified(copies, reason: .visual)
        return .saved
    }
}
