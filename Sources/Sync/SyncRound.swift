import Foundation

typealias RoundResult = ProgressSnapshot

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
        index = LibraryIndex(store, library, encoder, budget: budget, allowed: self.allowed)
        analyzer = SourceAnalyzer(store: store, encoder: encoder, budget: budget, reads: reads,
                                  knownPhotos: index.exactPhotos, allowed: self.allowed)
        writer = LibraryWriter(store, library, reads: reads, timeout: writeTimeout)
        writer.lateSettlement = permit?.lateSettlement
        if let permit { writer.submittedRemoval = permit.submittedRemoval }
    }

    private var sourceOrder = [String: Int]()
    private lazy var live = LivePhoto(index: index, writer: writer, analyzer: analyzer, sourceOrder: sourceOrder) { [unowned self] in
        try self.skip($0, reason: $1)
    }
    private var progress = ProgressSnapshot()
    private var waiting = [PairGroup]()

    func run(sources: [SourceFolder], report: (ProgressSnapshot) -> Void = { _ in }) async -> RoundResult {
        report(progress)
        do {
            try check()
            if try store.pending()?.0.kind == .removal {
                progress.waitForWrite(.removal, submitted: store.awaitingRemoval)
                report(progress)
                try await checkSources(sources.filter(\.enabled))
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
            try store.checkContinuity(catalog)
            guard try writer.reconcile(catalog) else { throw SyncInterrupted.uncertain }
            try await index.refresh(catalog) { snapshot in
                self.progress = snapshot
                report(snapshot)
            }
            try check()
            let enabled = sources.filter(\.enabled)
            sourceOrder = Dictionary(uniqueKeysWithValues: enabled.enumerated().map { ($1.id, $0) })
            progress.sources = enabled.map { SourceProgress(sourceID: $0.id) }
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
            try await scan(enabled, report: report)
            try check()
            progress.stage = .completion
            report(progress)
            var result = try await live.finish(waiting)
            try await PhotoUpgradeReview(index: index).append(to: &result)
            progress.cleanup = result.cleanup
            progress.addIssues(result.issues)
            try check()
            progress.finishScan(modelAvailable: index.modelAvailable)
        } catch is CancellationError {
            progress.phase = .paused
        } catch SyncInterrupted.uncertain {
            progress.waitForWrite((try? store.pending()?.0.kind) ?? (requested.isEmpty ? .create : .removal),
                                  submitted: store.awaitingRemoval)
        } catch SyncInterrupted.libraryChanged {
            progress.phase = .waiting
            progress.message = "等待“照片”更新已保存的项目"
        } catch {
            progress.phase = .action
            progress.message = error.localizedDescription
            if let kind = try? store.pending()?.0.kind { progress.waitForWrite(kind, submitted: store.awaitingRemoval) }
        }
        progress.imported = writer.imported
        progress.recovered = writer.recovered
        progress.targets = writer.targets.count
        if progress.phase == .action || progress.phase == .paused { progress.blockedStage = progress.stage }
        progress.stage = .idle
        return progress
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    // A missing delete callback prevents writes, not a lightweight status check.
    private func checkSources(_ folders: [SourceFolder]) async throws {
        for folder in folders {
            try check()
            var status = SourceProgress(sourceID: folder.id, state: .reachable)
            do {
                try await reads.perform(folder.id) { try folder.checkReadable() }
            } catch is CancellationError { throw CancellationError() }
            catch { progress.issues.append(status.stop(error)) }
            progress.sources.append(status)
        }
    }

    private func scan(_ roots: [SourceFolder], report: (ProgressSnapshot) -> Void) async throws {
        let scans = roots.map { SourceScan($0, round: self) }
        var queue = Array(scans.indices)
        try await withThrowingTaskGroup(of: (Int, Result<FolderBatch?, Error>).self) { group in
            var running = 0
            while running > 0 || !queue.isEmpty {
                try check()
                while running < 4 && !queue.isEmpty {
                    let slot = queue.removeFirst()
                    running += 1
                    group.addTask {
                        do { return (slot, .success(try await scans[slot].next())) }
                        catch is CancellationError { throw CancellationError() }
                        catch let error as StorageError { throw error }
                        catch { return (slot, .failure(error)) }
                    }
                }
                guard let (slot, result) = try await group.next() else { break }
                running -= 1
                try check()
                switch result {
                case .success(nil):
                    progress.sources[slot].state = .finished
                    continue
                case .failure(let error):
                    let issue = progress.sources[slot].stop(error)
                    progress.issues.append(issue)
                case .success(let batch?):
                    progress.sources[slot].state = .reading
                    queue.append(slot)
                    record(batch, slot: slot)
                    try await consume(batch.jobs, slot: slot, report: report)
                }
                progress.imported = writer.imported
                progress.targets = writer.targets.count
                report(progress)
            }
        }
    }

    private func record(_ batch: FolderBatch, slot: Int) {
        progress.sources[slot].discovered += batch.discovered
        progress.sources[slot].processed += batch.processed
        progress.sources[slot].previous += batch.previous
        progress.discovered += batch.discovered
        progress.processed += batch.processed
        progress.skipped += batch.skipped
        progress.addIssues(batch.issues)
        for issue in batch.issues { progress.sources[slot].reasons[issue.diagnosticKey, default: 0] += 1 }
    }

    private func consume(_ jobs: [[Candidate]], slot: Int, report: (ProgressSnapshot) -> Void) async throws {
        var ordinary = [Candidate]()
        for group in jobs {
            try check()
            if group.contains(where: \.needsModel) { index.modelFailed() }
            progress.processed += group.count
            progress.sources[slot].processed += group.count
            do {
                switch try await live.resolve(group) {
                case .ordinary:
                    for input in group {
                        if index.contains(input) { try skip([input], reason: "原件内容相同") }
                        else { ordinary.append(input) }
                    }
                case .resolved: break
                case .deferUntilEnd:
                    if let id = group.first?.info.liveID { waiting.append(PairGroup(id: id, inputs: group)) }
                case .blocked:
                    let unknown = index.hasUnknownNative
                    progress.issues.append(Issue(stage: .verify, path: group[0].file.fileKey,
                        reason: unknown ? "等待核对已有实况照片" : "实况照片的版本或原件存在冲突",
                        code: unknown ? .unverified : .pairConflict))
                }
            } catch { try handle(error, file: group[0].file) }
        }

        try await importReady(ordinary, slot: slot, report: report)
    }

    private func importReady(_ inputs: [Candidate], slot: Int, report: (ProgressSnapshot) -> Void) async throws {
        let ordinary = BatchMatcher.prioritized(inputs)
        var batch = BatchMatcher()
        let matches = index.photoMatches(ordinary)
        for (var input, match) in zip(ordinary, matches) {
            try check()
            let file = input.file
            if file.kind == .video {
                do {
                    let issues = try await index.prepareMovie(&input, analyzer: analyzer) { current, total in
                        var state = progress
                        state.message = "正在核对视频原件 · \(current) / \(total)"
                        report(state)
                    }
                    progress.addIssues(issues)
                } catch { try readFailure(error, file: file, slot: slot); continue }
            }
            try check()
            // An earlier save in this batch can establish an exact match.
            let original = index.originalMatch(input)
            var sameVideo = false
            if file.kind == .video && original != .identical {
                progress.addIssues(try await index.prepareVideos([input]))
                try check()
                sameVideo = index.matchesVideo(input)
            }
            let lower: [String]
            switch batch.decide(input, original: original, photo: match,
                                modelAvailable: index.modelAvailable, sameVideo: sameVideo) {
            case .skip(let reason):
                try skip([input], reason: reason)
                continue
            case .waitForModel:
                progress.retryCount += 1
                continue
            case .waitForOriginal:
                try readFailure(SyncProblem("有可能相同的图库原件尚未核对，暂缓导入", code: .unverified),
                                file: file, slot: slot)
                continue
            case .save(let ids):
                lower = ids
            }
            // Also retain a newly imported movie as exact history if Photos later loses the asset.
            if input.analysis.content == nil {
                do { input.analysis.content = try await analyzer.content(of: file, input: Resource(file.url)) }
                catch { try readFailure(error, file: file, slot: slot); continue }
            }
            do {
                let resource = Resource(file.url)
                let upload = Import(files: [file], photo: file.kind == .photo ? resource : nil,
                                    video: file.kind == .video ? resource : nil,
                                    upgrade: try PhotoUpgradeReview(index: index).proposed(input, replacing: lower))
                let target = try await writer.create(upload, allowed: allowed)
                try index.register(target, analysis: input.analysis, sourceName: file.name, sourceSize: file.byteCount)
                batch.register(target, from: input)
            } catch { try handle(error, file: file) }
        }
    }

    private func readFailure(_ error: Error, file: SourceFile, slot: Int) throws {
        if error is StorageError || error is CancellationError || error is LibraryUnavailable { throw error }
        let issue = Issue(stage: .read, path: file.fileKey, error: error)
        progress.addIssues([issue])
        progress.sources[slot].reasons[issue.diagnosticKey, default: 0] += 1
    }

    private func handle(_ error: Error, file: SourceFile) throws {
        if error is SyncInterrupted || error is StorageError || error is CancellationError || error is LibraryUnavailable { throw error }
        let code = (error as? SyncProblem)?.code
        let verify = code == .pairConflict || code == .unverified
        let issue = Issue(stage: verify ? .verify : .write, path: file.fileKey, error: error)
        progress.addIssues([issue])
        if let slot = sourceOrder[file.sourceID] { progress.sources[slot].reasons[issue.diagnosticKey, default: 0] += 1 }
    }

    private func skip(_ group: [Candidate], reason: String) throws {
        for item in group { try store.record(item.file, skipped: reason) }
        progress.skipped += group.count
        progress.decisions[reason, default: 0] += group.count
    }
}
