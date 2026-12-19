import Foundation

enum PairDecision { case ordinary([Candidate]), resolved, deferUntilEnd, blocked }
struct PairGroup {
    let id: String
    let inputs: [Candidate]
    var complete: Bool { Set(inputs.map(\.info.kind)).count == 2 }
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

struct LivePhoto {
    let index: LibraryIndex
    let writer: LibraryWriter
    let analyzer: SourceAnalyzer
    let sourceOrder: [String: Int]
    let onSkip: ([Candidate], String) throws -> Void

    private var verification: LivePhotoVerification { LivePhotoVerification(index: index) }

    func resolve(_ inputs: [Candidate]) async throws -> PairDecision {
        guard let id = inputs.first?.info.liveID else { return .ordinary(inputs) }
        let members = index.members(of: id)
        let native = members.filter(\.live)
        let known = try index.store.pair(id)
        if let known, known.status == .deleted || index.assets[known.target] == nil {
            try onSkip(inputs, "已移除的实况照片")
            return .resolved
        }
        if let target = native.first {
            do {
                guard !index.hasUnknownNative else { return .blocked }
                // Never collapse the two halves against different assets.
                if try await exactTarget(inputs, among: native) {
                    try onSkip(inputs, "原件内容相同")
                    return .resolved
                }
                if let decision = try await editedPair(id, inputs) { return decision }
                if native.count > 1 || Set(inputs.map(\.info.kind)).count == 2 { return .deferUntilEnd }
                guard target.inUserLibrary, !target.protected, known == nil || known?.target == target.id else { return .blocked }
                return try await reuse(target, id: id, inputs: inputs, known: known)
            } catch let issue as Issue { throw issue }
            catch {
                try SyncInterrupted.propagate(error)
                throw Issue(stage: .verify, path: native.count == 1 ? target.name : id, error: error)
            }
        }
        let kinds = Set(inputs.map(\.info.kind) + members.map(\.kind))
        if kinds.count < 2 { return .ordinary(inputs) }
        guard known == nil, !index.hasUnknownNative else { return .blocked }
        if let decision = try await editedPair(id, inputs) { return decision }
        if !members.isEmpty { return .deferUntilEnd }
        try await create(id, inputs, [])
        return .resolved
    }

    // The directories still own these loose halves. Only an exact match may
    // consume both here. Otherwise each must pass its original checks.
    func coveredLoosePair(_ id: String, _ inputs: [Candidate]) async throws -> Bool {
        guard !index.hasUnknownNative else { return false }
        if let known = try index.store.pair(id), known.status == .deleted || index.assets[known.target] == nil {
            return false
        }
        if try await exactTarget(inputs, among: natives(id)) {
            for input in inputs { try await read(input.file, writer.reads.validate) }
            try index.check()
            try onSkip(inputs, "原件内容相同")
            return true
        }
        return try await editedPair(id, inputs) != nil
    }

    // Resolve whole source sets before they compete for an original pairing.
    private func editedPair(_ id: String, _ inputs: [Candidate]) async throws -> PairDecision? {
        guard !index.editedCandidates(id).isEmpty else { return nil }
        let stills = inputs.filter { $0.file.kind == .photo }
        let movies = inputs.filter { $0.file.kind == .video }
        guard movies.count == 1, let movie = movies.first,
              let representative = representativeStill(stills), let photo = representative.analysis.content else { return nil }
        let motion: ContentID
        if let saved = movie.analysis.content { motion = saved }
        else { motion = try await content(of: movie.file) }
        guard try await index.matchesEditedLive(id, photo: photo, motion: motion) else { return nil }
        let covered = stills.filter { $0.analysis.content == photo } + [movie]
        try await skipEdited(covered)
        let remaining = stills.filter { $0.analysis.content != photo }
        return remaining.isEmpty ? .resolved : .ordinary(remaining)
    }

    private func skipEdited(_ inputs: [Candidate]) async throws {
        for input in inputs {
            try index.check()
            try await read(input.file, writer.reads.validate)
        }
        try index.check()
        if !inputs.isEmpty { try onSkip(inputs, EditedInput.skipReason) }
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
            guard try await index.library.playable(target), try await index.library.lookup(target.id) == target else {
                throw SyncProblem("等待确认已有实况照片可播放", code: .unverified)
            }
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

    private func skipCopies(_ copies: [Candidate]) async throws {
        for item in copies {
            try index.check()
            try await read(item.file, writer.reads.validate)
        }
        try index.check()
        if !copies.isEmpty { try onSkip(copies, "视觉匹配且尺寸覆盖") }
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
                       verified: LiveVersion? = nil) async throws -> PairDecision {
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
            guard try await matches(input.file, original) else { return .blocked }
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
        guard try await index.library.lookup(target.id) == target else {
            throw SyncProblem("实况照片已变化，等待下轮核对", code: .unverified)
        }
        try index.check()
        if record != known { try index.store.save(record) }
        if !exact.isEmpty { try onSkip(exact, "已有对应实况照片") }
        try await skipCopies(visual)
        return .resolved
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
        let movies = copies.filter { $0.info.kind == .video }
        for movie in movies { try await read(movie.file, writer.reads.validate) }
        try await skipCopies(copies.filter { $0.info.kind == .photo })
        if !movies.isEmpty { try onSkip(movies, "已有对应实况照片") }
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
            if case .blocked = try await reuse(best.asset, id: id, inputs: sources, known: prior, verified: best) {
                throw pairConflict(groups, "独立来源与保留的实况原件不匹配")
            }
            return selection
        }
        let winner = try winningPair(groups, over: best)
        try selection.snapshot.checkChanges()
        try index.check()
        guard try await index.library.lookup(best.asset.id) == best.asset else {
            throw SyncProblem("实况照片已变化，等待下轮核对", code: .unverified)
        }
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

    private func review(_ id: String, _ groups: [PairGroup], _ singles: [Asset],
                        issues: inout [Issue]) async throws -> CleanupGroup? {
        var record = try index.store.pair(id)
        if var previous = record {
            if previous.status == .deleted { return nil }
            if index.assets[previous.target] == nil {
                previous.status = .deleted
                try index.store.save(previous)
                return nil
            }
        }
        let complete = groups.filter(\.complete)
        let sources = groups.flatMap(\.inputs)
        var targets = natives(id)
        let hadNative = !targets.isEmpty
        var copies = [Candidate]()
        if !hadNative && record == nil {
            guard Set(singles.map(\.kind) + sources.map(\.info.kind)).count == 2 else { return nil }
            guard !index.hasUnknownNative else { throw SyncProblem("等待核对已有实况照片", code: .unverified) }
            if let first = complete.first {
                // Complete sources do not need to borrow a byte-identical still from Photos.
                let inputs = complete.count == 1 ? first.inputs : try winningPair(complete, over: nil) ?? []
                try await create(id, inputs, [])
                copies = complete.flatMap(\.inputs).filter { source in !inputs.contains { $0.file == source.file } }
            } else {
                guard try await create(id, sources, singles) else { return nil }
            }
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

    func finish(_ groups: [PairGroup], holding: (String, [PairGroup]) -> Bool,
                onReadFailure: (Issue) async throws -> Void) async throws -> CleanupSummary {
        var result = CleanupSummary()
        let waiting = Dictionary(grouping: groups, by: \.id)
        let ids = Set(index.groups.keys).union(waiting.keys)
        for identity in ids.sorted() {
            try index.check()
            let singles = index.members(of: identity).filter { !$0.live }
            let sources = waiting[identity] ?? []
            if holding(identity, sources) { continue }
            do {
                if let group = try await review(identity, sources, singles, issues: &result.issues) {
                    result.cleanup.append(group)
                }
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

    @discardableResult
    private func create(_ id: String, _ sources: [Candidate], _ old: [Asset], replacing: NativeSnapshot? = nil) async throws -> Bool {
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
        var movieContent = videos.first?.analysis.content
        if let movie = videos.first, movieContent == nil {
            movieContent = try await content(of: movie.file)
        }
        // For completion using existing singles, compare the actual two resources.
        // Both components have already been checked against any inputs supplied.
        if !old.isEmpty, !index.editedCandidates(id).isEmpty {
            let stillID = try representative?.analysis.content ?? photo.contentID()
            let motionID = try movieContent ?? video.contentID()
            if try await index.matchesEditedLive(id, photo: stillID, motion: motionID) {
                for asset in old {
                    guard try await index.library.lookup(asset.id) == asset else {
                        throw SyncProblem("图库原件已变化，等待重新核对", code: .unverified)
                    }
                }
                try await skipEdited(inputs)
                try await skipCopies(copies)
                return false
            }
        }
        let members = index.members(of: id).map { replacing?.assets[$0.id] ?? $0 }
        let edited = members.filter { $0.edited && $0.kind == .photo }.map(\.id)
        let upload = Import(files: inputs.map(\.file), photo: photo, video: video, previous: old,
                            identity: id, audio: motion.hasAudio, replacing: replacing,
                            replacedEdits: representative == nil || edited.isEmpty ? nil : edited)
        let target = try await writer.create(upload, allowed: index.allowed)
        var analysis = Analysis(info: still)
        if let candidate = inputs.first(where: { $0.info.kind == .photo }) {
            analysis.print = candidate.analysis.print
            analysis.content = candidate.analysis.content
        } else if let asset = old.first(where: { $0.kind == .photo }) {
            let saved = try index.store.cached(asset.key, part: .original, version: asset.revision)
            if saved.visualReady { analysis.print = saved.previous }
            analysis.content = index.signature(asset, .original)
        }
        let movie = videos.first
        let oldMovie = old.first { $0.kind == .video }
        let motionContent = oldMovie.flatMap { index.signature($0, .original) } ?? movieContent
        try index.register(target, analysis: analysis, motion: motionContent, motionSize: movie?.file.byteCount)
        try await skipCopies(copies)
        return true
    }
}
