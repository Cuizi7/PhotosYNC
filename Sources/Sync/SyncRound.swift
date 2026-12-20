import Foundation

final class SyncRound {
    typealias EntryReader = (SourceFolder, [URL], SourceReads) async throws -> DirectoryPage

    let store: Store
    let library: PhotoLibrary
    let index: LibraryIndex
    let analyzer: SourceAnalyzer
    let writer: LibraryWriter
    let allowed: () -> Bool
    let reads: SourceReads
    private let requested: [CleanupGroup]
    private let confirmingEdits: Bool
    private let otherSourcesOffline: Bool
    let listing: ((SourceFolder, URL) async throws -> DirectoryPage)?
    let readEntries: EntryReader

    init(store: Store, library: PhotoLibrary, encoder: VisualEncoder, budget: Int = 2 << 30,
         reads: SourceReads = SourceReads(), allowed: @escaping () -> Bool = { true },
         permit: RunPermit? = nil, writeTimeout: Duration = .seconds(60),
         readEntries: @escaping EntryReader = {
             try await $0.describeEntries($1, reads: $2)
         },
         listing: ((SourceFolder, URL) async throws -> DirectoryPage)? = nil) {
        self.store = store
        self.library = library
        self.reads = reads
        self.listing = listing.map { list in
            { folder, url in try await reads.perform(folder.id) { try await list(folder, url) } }
        }
        self.readEntries = readEntries
        self.allowed = permit?.allowed ?? allowed
        requested = permit?.cleanup ?? []
        confirmingEdits = permit?.confirmingEdits == true
        otherSourcesOffline = permit?.otherSourcesOffline ?? true
        index = LibraryIndex(store, library, encoder, budget: budget, allowed: self.allowed)
        analyzer = SourceAnalyzer(store: store, encoder: encoder, budget: budget, reads: reads,
                                  knownPhotos: index.exactPhotos, allowed: self.allowed)
        writer = LibraryWriter(store, library, reads: reads, timeout: writeTimeout,
                               retryRejectedVideos: permit?.retryRejectedVideos == true)
        writer.lateSettlement = permit?.lateSettlement
        if let permit { writer.submittedRemoval = permit.submittedRemoval }
    }

    private var roots = [SourceFolder]()
    private(set) var observed = [String: String]()
    private(set) var didCompleteScan = false
    private var sourceOrder = [String: Int]()
    private lazy var live = LivePhoto(index: index, writer: writer, analyzer: analyzer, sourceOrder: sourceOrder) { [unowned self] in
        self.countSkips($0.map(\.file), reason: $1)
    }
    private var progress = RoundResult()

    func run(sources: [SourceFolder], report: (RoundResult) -> Void = { _ in }) async -> RoundResult {
        report(progress)
        do {
            try check()
            if try store.pending()?.0.kind == .removal {
                progress.waitForWrite(.removal, submitted: store.awaitingRemoval)
                report(progress)
                try await checkSources(sources.filter(\.enabled), report: report)
                return progress
            }
            if !requested.isEmpty {
                progress.phase = .syncing
                progress.stage = .completion
                progress.message = "正在重新核对清理范围，提交后请在系统提示中确认"
                report(progress)
                progress.retired = try await LibraryCleanup(index: index, writer: writer).submit(requested, confirmingEdits: confirmingEdits)
                progress.stage = .idle
                progress.phase = .complete
                progress.message = "已清理 \(progress.retired) 个旧项目"
                return progress
            }
            let catalog = try await library.catalog()
            try check()
            try store.checkContinuity(catalog, areSharedAlbumCopies: library.areSharedAlbumCopies)
            try check()
            guard try writer.reconcile(catalog) else { throw SyncInterrupted.uncertain }
            progress = try await index.refresh(catalog) { snapshot in
                self.progress = snapshot
                report(snapshot)
            }
            try check()
            roots = sources.filter(\.enabled)
            sourceOrder = Dictionary(uniqueKeysWithValues: roots.enumerated().map { ($1.id, $0) })
            progress.sources = roots.map { SourceProgress(sourceID: $0.id) }
            let activated = try store.setting("activated") == "1"
            guard activated else {
                progress.phase = .action
                progress.message = "请添加并启用来源目录"
                progress.stage = .idle
                return progress
            }
            progress.phase = .syncing
            progress.stage = .sources
            report(progress)
            try await scan(report: report)
            try check()
            progress.stage = .completion
            report(progress)
            var result = try await live.finish(stopped: stopped, importSingles: { singles in
                try await self.importReady(singles, report: report)
            }, onReadFailure: { issue in
                try await self.recordFailures([issue])
                report(self.progress)
            })
            try await PhotoUpgradeReview(index: index).append(to: &result)
            progress.relationships = try relationshipPresence()
            progress.cleanup = result.cleanup
            progress.addIssues(result.issues)
            try check()
            progress.libraryChanges = index.changes.summary
            didCompleteScan = true
            progress.finishScan(modelAvailable: index.modelAvailable, otherSourcesOffline: otherSourcesOffline)
        } catch is CancellationError {
            progress.phase = .paused
        } catch SyncInterrupted.uncertain {
            progress.waitForWrite((try? store.pending()?.0.kind) ?? (requested.isEmpty ? .create : .removal),
                                  submitted: store.awaitingRemoval)
        } catch SyncInterrupted.libraryChanged(let issue) {
            do {
                if let issue { try await recordFailures([issue]) }
                progress.phase = .partial
                progress.message = "已保存，待下次核对图库"
            } catch is CancellationError {
                progress.phase = .paused
            } catch {
                progress.phase = .action
                progress.message = error.localizedDescription
            }
        } catch {
            progress.phase = .action
            progress.message = error.localizedDescription
            if let kind = try? store.pending()?.0.kind { progress.waitForWrite(kind, submitted: store.awaitingRemoval) }
        }
        updateImports()
        progress.recovered = writer.recovered
        if progress.phase == .action || progress.phase == .paused { progress.blockedStage = progress.stage }
        progress.stage = .idle
        return progress
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func updateImports() {
        progress.targets = writer.targets.count
        for (id, count) in writer.imports {
            if let slot = sourceOrder[id] { progress.sources[slot].imported = count }
        }
    }

    // A missing delete callback prevents writes, not a lightweight status check.
    private func checkSources(_ folders: [SourceFolder], report: (RoundResult) -> Void) async throws {
        progress.sources = folders.map { SourceProgress(sourceID: $0.id) }
        for (slot, folder) in folders.enumerated() {
            try check()
            let access = try await folder.probe(using: reads)
            try check()
            switch access {
            case .ready: progress.sources[slot].state = .reachable
            case .offline: progress.sources[slot].state = .offline
            case .failed(let issue): progress.failSource(at: slot, with: issue)
            }
            report(progress)
        }
    }

    private func scan(report: (RoundResult) -> Void) async throws {
        let scans = roots.map { SourceScan($0, round: self) }
        var queue = scans.indices.map { (slot: $0, tracks: [SourceFile]()) }
        try await withThrowingTaskGroup(of: (Int, RootAccess<FolderBatch?>).self) { group in
            var running = 0
            while running > 0 || !queue.isEmpty {
                try check()
                while running < 4 && !queue.isEmpty {
                    let (slot, tracks) = queue.removeFirst()
                    running += 1
                    group.addTask { [scan = scans[slot]] in
                        let result = try await scan.folder.access { try await scan.next(inspecting: tracks) }
                        return (slot, result)
                    }
                }
                guard let (slot, result) = try await group.next() else { break }
                running -= 1
                try check()
                var tracks = [SourceFile]()
                switch result {
                case .ready(nil):
                    progress.sources[slot].state = .finished
                    continue
                case .offline:
                    progress.sources[slot].state = .offline
                case .failed(let issue):
                    progress.failSource(at: slot, with: issue)
                case .ready(let batch?):
                    progress.sources[slot].state = .reading
                    record(batch, slot: slot)
                    try await recordFailures(batch.issues)
                    tracks = try await checkVideos(in: batch, scan: scans[slot], slot: slot, report: report)
                    try await consume(batch.jobs, slot: slot, report: report)
                    if progress.sources[slot].stopped { live.hold(batch.heldIdentities) }
                }
                updateImports()
                report(progress)
                if progress.sources[slot].stopped {
                    live.hold(try scans[slot].pendingIdentities(including: tracks))
                } else {
                    queue.append((slot, tracks))
                }
            }
        }
    }

    private func relationshipPresence() throws -> [String: RelationshipPresence] {
        let completed = Set(progress.sources.filter { $0.state == .finished }.map(\.sourceID))
        let allEnabled = try store.sources().filter(\.enabled).allSatisfy { completed.contains($0.id) }
        let complete = allEnabled && progress.sources.allSatisfy { $0.state == .finished } &&
            !progress.issues.contains { $0.stage == .directory || ($0.sourceID != nil && $0.retryable) }
        let prefixes = completed.map { $0 == "/" ? "/" : $0 + "/" }
        var result = [String: RelationshipPresence]()
        try store.execute("SELECT target,path,stamp FROM links") { row in
            guard let id = row.text(0), let path = row.text(1), let stamp = row.text(2) else { return }
            var presence = result[id] ?? RelationshipPresence(
                photos: index.presence(of: id), disk: .missing)
            if observed[path] == stamp {
                presence.disk = .present
            } else if presence.disk != .present &&
                       (!complete || observed[path] != nil || !prefixes.contains(where: path.hasPrefix)) {
                presence.disk = .unknown
            }
            result[id] = presence
        }
        return result
    }

    private func record(_ batch: FolderBatch, slot: Int) {
        observed.merge(batch.observations) { _, new in new }
        progress.sources[slot].discovered += batch.discovered
        progress.sources[slot].processed += batch.processed
        progress.sources[slot].previous += batch.previous
        progress.sources[slot].skipped += batch.skipped
    }

    private func stopped(_ file: SourceFile) -> Bool {
        guard let slot = sourceOrder[file.sourceID] else { return false }
        return progress.sources[slot].stopped
    }

    // Recheck only the owner of a source read. Photos failures never probe a folder.
    private func recordFailures(_ issues: [Issue]) async throws {
        var checked = Set<Int>()
        for issue in issues {
            guard issue.needsRootCheck, let id = issue.sourceID, let slot = sourceOrder[id] else {
                progress.record(issue)
                continue
            }
            if !progress.sources[slot].stopped && checked.insert(slot).inserted {
                let access = try await roots[slot].probe(using: reads)
                try check()
                switch access {
                case .ready: break
                case .offline: progress.sources[slot].state = .offline
                case .failed(let notice): progress.failSource(at: slot, with: notice)
                }
            }
            if progress.sources[slot].state == .offline && issue.code == .fileMissing {
                reads.discardDisconnectedRead(issue.path)
            } else {
                progress.record(issue)
            }
        }
    }

    private func consume(_ jobs: [[Candidate]], slot: Int, report: (RoundResult) -> Void) async throws {
        var ordinary = [Candidate]()
        for group in jobs {
            try check()
            guard let first = group.first, live.canProcess(first, stopped: progress.sources[slot].stopped) else { continue }
            if group.contains(where: \.needsModel) { index.modelFailed() }
            progress.sources[slot].processed += group.count
            do {
                ordinary += try await live.accept(group)
            } catch {
                try await handle(error, file: first.file)
                if stopped(first.file) { live.hold(first.info.liveID) }
            }
        }
        try await importReady(ordinary, report: report)
    }

    // Index changes are serialized here. Each video needs at most one track
    // inspection, performed by its directory worker alongside other sources.
    private func checkVideos(in batch: FolderBatch, scan: SourceScan, slot: Int,
                             report: (RoundResult) -> Void) async throws -> [SourceFile] {
        func fail(_ file: SourceFile, _ issue: Issue) async throws {
            try scan.noteFailure(file)
            progress.sources[slot].processed += 1
            try await recordFailures([issue])
        }
        func unresolved(_ file: SourceFile, _ mode: LibraryIndex.MovieCheck, parserIssue: Issue? = nil) async throws -> Bool {
            guard !progress.sources[slot].stopped else { return true }
            do {
                guard let id = try await compareMovie(file, check: mode, report: report),
                      index.isOrdinaryVideo(id), let match = index.exactMatch(file, content: id) else { return true }
                try await associate(file, content: id, match: match)
                progress.sources[slot].processed += 1
            } catch is StaleAsset {
                try scan.noteFailure(file)
                if let parserIssue { progress.record(parserIssue) }
                index.changes.deferDecision()
                progress.sources[slot].processed += 1
            } catch {
                try SyncInterrupted.propagate(error)
                try await fail(file, Issue(stage: .read, file: file, error: error))
            }
            return false
        }

        var tracks = [SourceFile]()
        for file in batch.videos {
            if try await unresolved(file, file.isMOV ? .possiblePair : .original) { tracks.append(file) }
        }
        for (file, issue) in batch.unreadableMovies {
            // Losing the source prevents further comparisons, but cannot
            // erase a parser failure that has already occurred.
            if try await unresolved(file, .original, parserIssue: issue) { try await fail(file, issue) }
            else if progress.sources[slot].stopped { progress.record(issue) }
        }
        return tracks
    }

    private func compareMovie(_ file: SourceFile, check mode: LibraryIndex.MovieCheck,
                              report: (RoundResult) -> Void) async throws -> ContentID? {
        try check()
        let (content, issues) = try await index.prepareMovie(file, check: mode, analyzer: analyzer) { current, total in
            var state = progress
            state.message = "正在核对视频原件 · \(current) / \(total)"
            report(state)
        }
        try check()
        progress.addIssues(issues)
        return content
    }

    private func importReady(_ inputs: [Candidate], report: (RoundResult) -> Void) async throws {
        var unmatched = [Candidate]()
        for input in inputs {
            try check()
            guard live.canProcess(input, stopped: stopped(input.file)) else { continue }
            if let match = index.exactMatch(input.file, content: input.analysis.content) {
                do { try await associate(input.file, content: input.analysis.content, match: match) }
                catch { try await readFailure(error, file: input.file) }
            } else { unmatched.append(input) }
        }
        let ordinary = BatchMatcher.prioritized(unmatched)
        var batch = BatchMatcher()
        let matches = index.photoMatches(ordinary)
        for (var input, proposed) in zip(ordinary, matches) {
            try check()
            let file = input.file
            // A single half can still have a partner in a later source.
            defer {
                if stopped(file) { live.hold(input.info.liveID) }
            }
            if stopped(file) { continue }
            if file.kind == .video {
                do {
                    if let id = try await compareMovie(file, check: .unpaired, report: report) {
                        input.analysis.content = id
                    }
                } catch { try await readFailure(error, file: file); continue }
            }
            try check()
            // An earlier save in this batch can establish an exact match.
            var sameVideo: String?
            if file.kind == .video, index.exactMatch(file, content: input.analysis.content) == nil {
                progress.addIssues(try await index.prepareVideos([input]))
                try check()
                sameVideo = index.videoTarget(input)
            }
            let match = index.currentMatch(proposed, for: input)
            let lower: [String]
            switch batch.decide(input, original: index.originalMatch(input), photo: match,
                                modelAvailable: index.modelAvailable, sameVideo: sameVideo) {
            case .skip(let match):
                do { try await associate(file, content: input.analysis.content, match: match, candidate: input) }
                catch { try await readFailure(error, file: file) }
                continue
            case .waitForModel:
                progress.retryCount += 1
                continue
            case .waitForOriginal:
                try await readFailure(SyncProblem("有可能相同的图库原件尚未核对，暂缓导入", code: .unverified),
                                file: file)
                continue
            case .save(let ids):
                lower = ids
            }
            // Also retain a newly imported movie as exact history if Photos later loses the asset.
            if input.analysis.content == nil {
                do { input.analysis.content = try await analyzer.content(of: file, input: Resource(file.url)) }
                catch { try await readFailure(error, file: file); continue }
            }
            do {
                if file.kind == .video, let id = input.analysis.content, let edited = try await index.editedTarget(.video(id)) {
                    do { try await associate(file, content: id, match: Match(target: edited.id, reason: .edited)) }
                    catch { try await readFailure(error, file: file) }
                    continue
                }
                if match.deferred || index.shouldDefer(input) {
                    index.changes.deferDecision()
                    live.hold(input.info.liveID)
                    continue
                }
                let resource = Resource(file.url)
                let upload = Import(files: [file], photo: file.kind == .photo ? resource : nil,
                                    video: file.kind == .video ? resource : nil,
                                    upgrade: try PhotoUpgradeReview(index: index).proposed(input, replacing: lower))
                let target = try await writer.create(upload, allowed: allowed)
                try index.register(target, analysis: input.analysis, sourceName: file.name, sourceSize: file.byteCount)
                batch.register(target, from: input)
            } catch is StaleAsset {
                index.changes.deferDecision()
                live.hold(input.info.liveID)
            } catch { try await handle(error, file: file) }
        }
    }

    private func readFailure(_ error: Error, file: SourceFile) async throws {
        try SyncInterrupted.propagate(error)
        if error is StaleAsset {
            index.changes.deferDecision()
            live.hold(try store.previousPairIdentity(at: file.fileKey))
            return
        }
        try await recordFailures([Issue(stage: .read, file: file, error: error)])
    }

    private func handle(_ error: Error, file: SourceFile) async throws {
        try SyncInterrupted.propagate(error)
        if let issue = error as? Issue {
            try await recordFailures([issue])
            return
        }
        let code = (error as? SyncProblem)?.code
        let verify = code == .pairConflict || code == .unverified
        progress.record(Issue(stage: verify ? .verify : .write, file: file, error: error))
    }

    private func associate(_ file: SourceFile, content: ContentID?, match initial: Match,
                           candidate: Candidate? = nil) async throws {
        let digest: ContentID
        if let content { digest = content }
        else { digest = try await analyzer.content(of: file, input: Resource(file.url)) }
        let prior = index.associated.previous(file)
        var match = initial
        while prior?.target != match.target || prior?.content != digest || index.changes.isInvalid(match.target) ||
                index.currentAsset(match.target).map({ $0.revision == nil }) == true {
            if let asset = index.assets[match.target], try await !index.confirm(asset) {
                guard let other = index.alternative(for: file, content: digest, candidate: candidate) else {
                    throw StaleAsset()
                }
                match = other
                continue
            }
            try await reads.validate(file)
            try check()
            let basis: LinkBasis
            switch match.reason {
            case .original: basis = .original
            case .visual: basis = .visual
            case .edited: basis = .edited
            case .live, .removedLive: basis = .live
            case .sameVideo: basis = .sameVideo
            }
            let link = FileLink(path: file.fileKey, stamp: file.stamp, target: match.target,
                                role: file.kind == .photo ? .still : .video, basis: basis, content: digest,
                                matchedID: match.matchedID)
            try index.record([link], target: match.target)
            break
        }
        countSkips([file], reason: match.reason)
    }

    private func countSkips(_ files: [SourceFile], reason: SkipReason) {
        for file in files {
            if let slot = sourceOrder[file.sourceID] { progress.sources[slot].skipped += 1 }
        }
        progress.decisions[reason.rawValue, default: 0] += files.count
    }
}
