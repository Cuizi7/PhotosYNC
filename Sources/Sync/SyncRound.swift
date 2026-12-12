import Foundation

typealias RoundResult = ProgressSnapshot

final class SyncRound {
    let store: Store
    let library: PhotoLibrary
    let index: LibraryIndex
    let writer: LibraryWriter
    let allowed: () -> Bool
    let reads: SourceReads
    let listing: (SourceFolder, URL) async throws -> DirectoryPage

    init(store: Store, library: PhotoLibrary, encoder: VisualEncoder, budget: Int = 2 << 30,
         reads: SourceReads = SourceReads(), allowed: @escaping () -> Bool = { true },
         listing: @escaping (SourceFolder, URL) async throws -> DirectoryPage = { try await $0.list($1) }) {
        self.store = store
        self.library = library
        self.reads = reads
        self.listing = listing
        self.allowed = allowed
        index = LibraryIndex(store, library, encoder, budget: budget)
        index.allowed = allowed
        writer = LibraryWriter(store, library, reads: reads)
    }


    private lazy var live = LivePhoto(index, writer: writer, allowed: allowed)
    private var progress = ProgressSnapshot()
    private var waiting = [PairGroup]()

    func run(sources: [SourceFolder], report: (ProgressSnapshot) -> Void = { _ in }) async -> RoundResult {
        report(progress)
        do {
            try check()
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
            let result = try await live.finish(waiting)
            progress.imported += result.imported
            progress.retired = result.retired
            progress.issues += result.issues
            try check()
            progress.phase = progress.issues.isEmpty && progress.retryCount == 0 ? .complete : .waiting
            if enabled.isEmpty && progress.phase == .complete {
                progress.phase = .action
                progress.message = "请添加或启用来源目录"
            }
            if !index.modelAvailable {
                progress.phase = .action
                progress.message = MediaError.unavailable.localizedDescription
            }
        } catch is CancellationError {
            progress.phase = .paused
        } catch SyncInterrupted.uncertain {
            progress.phase = .waiting
            progress.message = "上次图库写入尚未确认，已停止新的保存和清理"
        } catch SyncInterrupted.libraryChanged {
            progress.phase = .waiting
            progress.message = "等待“照片”更新已保存的项目"
        } catch {
            progress.phase = .action
            progress.message = error.localizedDescription
        }
        progress.stage = .idle
        return progress
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func scan(_ roots: [SourceFolder], report: (ProgressSnapshot) -> Void) async throws {
        var queue = roots.map { SourceScan($0, round: self) }
        try await withThrowingTaskGroup(of: (SourceScan, FolderBatch?).self) { group in
            var running = 0
            while running > 0 || !queue.isEmpty {
                try check()
                while running < 4 && !queue.isEmpty {
                    let source = queue.removeFirst()
                    running += 1
                    group.addTask {
                        do { return (source, try await source.next()) }
                        catch is CancellationError { throw CancellationError() }
                        catch let error as StorageError { throw error }
                        catch {
                            let issue = Issue(stage: .root, path: source.folder.id, reason: error.localizedDescription)
                            return (source, FolderBatch(issues: [issue]))
                        }
                    }
                }
                guard let (source, result) = try await group.next() else { break }
                running -= 1
                guard let batch = result else { continue }
                try check()
                progress.discovered += batch.discovered
                progress.processed += batch.processed
                progress.skipped += batch.skipped
                progress.issues += batch.issues
                if !batch.issues.contains(where: { $0.stage == .root }) { queue.append(source) }
                try await consume(batch.jobs)
                report(progress)
            }
        }
    }

    private func consume(_ jobs: [[Candidate]]) async throws {
        var ordinary = [Candidate]()
        for group in jobs {
            try check()
            for input in group {
                let file = input.file
                let old = try store.cached(file.fileKey, part: .original, version: file.stamp)
                if old.info == nil {
                    try store.saveInfo(input.info, key: file.fileKey, part: .original, version: file.stamp)
                }
                if input.needsModel { index.modelFailed() }
                if file.kind == .photo && !old.visualReady && !input.needsModel {
                    try store.savePrint(input.analysis.print, key: file.fileKey, part: .original, version: file.stamp)
                }
            }
            progress.processed += group.count
            do {
                switch try await live.resolve(group) {
                case .ordinary: ordinary.append(contentsOf: group)
                case .covered: try skip(group, reason: "已有对应实况照片")
                case .created: progress.imported += group.count
                case .later:
                    if let id = group.first?.info.liveID { waiting.append(PairGroup(id: id, inputs: group)) }
                case .waiting:
                    progress.issues.append(Issue(stage: .verify, path: group[0].file.fileKey, reason: "等待确认唯一的实况照片"))
                }
            } catch { try handle(error, file: group[0].file) }
        }

        var savedPhotos = [Fingerprint]()
        progress.issues += try await index.prepareVideos(ordinary)
        let matches = index.photoMatches(ordinary)
        for (input, photoMatch) in zip(ordinary, matches) {
            try check()
            let file = input.file
            if file.kind == .photo && !index.modelAvailable {
                progress.retryCount += 1
                continue
            }
            let duplicate: Bool
            if file.kind == .video {
                // A previous save in this batch may have introduced another filename.
                duplicate = index.matchesVideo(input)
            } else if let source = input.analysis.print {
                duplicate = photoMatch || savedPhotos.contains { Matching.covers($0, source: source) }
            } else {
                duplicate = false
            }
            if duplicate {
                try skip([input], reason: file.kind == .photo ? "视觉匹配且尺寸覆盖" : "同名视频且无明确冲突")
                continue
            }
            do {
                let resource = Resource(file.url)
                let upload = Import(files: [file], photo: file.kind == .photo ? resource : nil,
                                    video: file.kind == .video ? resource : nil)
                let target = try await writer.create(upload, allowed: allowed)
                try index.register(target, analysis: input.analysis, sourceName: file.name)
                if let fp = input.analysis.print { savedPhotos.append(fp) }
                progress.imported += 1
            } catch { try handle(error, file: file) }
        }
    }

    private func handle(_ error: Error, file: SourceFile) throws {
        if error is SyncInterrupted || error is StorageError || error is CancellationError || error is LibraryUnavailable { throw error }
        progress.issues.append(Issue(stage: .write, path: file.fileKey, reason: error.localizedDescription))
    }

    private func skip(_ group: [Candidate], reason: String) throws {
        for item in group { try store.record(item.file, skipped: reason) }
        progress.skipped += group.count
        progress.decisions[reason, default: 0] += group.count
    }
}
