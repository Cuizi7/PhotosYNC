import Foundation

struct FolderBatch {
    var observations = [String: String]()
    var discovered = 0
    var processed = 0
    var skipped = 0
    var previous = 0
    var issues = [Issue]()
    var heldIdentities = Set<String>()
    var videos = [SourceFile]()
    var unreadableMovies = [(file: SourceFile, issue: Issue)]()
    var jobs = [[Candidate]]()
}

final class SourceScan {
    let folder: SourceFolder
    private let store: Store
    private let analyzer: SourceAnalyzer
    private let reads: SourceReads
    private let listing: ((SourceFolder, URL) async throws -> DirectoryPage)?
    private let readEntries: SyncRound.EntryReader
    private let allowed: () -> Bool
    private var folders: [URL]
    private var rootEntries: [URL]?
    private var files = ArraySlice<SourceFile>()
    private var pairs = [String: [Candidate]]()
    private var held = Set<String>()
    private var ready = [[Candidate]]()

    // Only an interrupted scan needs to look up the last known identity of
    // enumerated files whose metadata has not yet been read this round.
    func pendingIdentities(including videos: [SourceFile]) throws -> Set<String> {
        for file in videos { try noteFailure(file) }
        for file in files {
            try check()
            try noteFailure(file)
        }
        return held.union(pairs.keys).union(ready.compactMap { $0.first?.info.liveID })
    }

    init(_ folder: SourceFolder, round: SyncRound) {
        self.folder = folder
        folders = [folder.root]
        store = round.store
        analyzer = round.analyzer
        allowed = round.allowed
        reads = round.reads
        listing = round.listing
        readEntries = round.readEntries
    }

    func next(inspecting videos: [SourceFile]) async throws -> FolderBatch? {
        try check()
        let directoryDone = files.isEmpty && videos.isEmpty && pairs.isEmpty && held.isEmpty
        guard !folders.isEmpty || !directoryDone || !ready.isEmpty else { return nil }
        var batch = FolderBatch()
        if !videos.isEmpty {
            for file in videos { try await analyze(file, into: &batch) }
        } else if ready.isEmpty {
            if directoryDone, let url = folders.last {
                if url == folder.root, listing == nil, rootEntries == nil {
                    // Publish the readable root before any entry attributes are read.
                    rootEntries = try await folder.entryURLs(in: url, reads: reads)
                    try check()
                    return batch
                }
                folders.removeLast()
                try await discover(url, into: &batch)
                // Publish directory diagnostics before media analysis starts.
                if url == folder.root && !files.isEmpty { return batch }
            }
            try await prepare(into: &batch)
        }
        // Publish pairs only after every video in this directory is accounted for.
        if files.isEmpty && batch.videos.isEmpty && batch.unreadableMovies.isEmpty {
            for (id, group) in pairs {
                if held.contains(id) { batch.processed += group.count }
                else { ready.append(group) }
            }
            // The round may confirm an outage only after this directory has drained.
            batch.heldIdentities = held
            pairs.removeAll()
            held.removeAll()
        }
        while batch.jobs.count < 8, var group = ready.popLast() {
            try check()
            if let limited = try analyzer.loadPrints(for: &group) {
                batch.processed += group.count
                batch.issues.append(Issue(stage: .read, file: limited, error: MediaError.overBudget))
            } else {
                batch.jobs.append(group)
            }
        }
        try check()
        return batch
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func discover(_ url: URL, into batch: inout FolderBatch) async throws {
        let page: DirectoryPage
        do {
            if let listing {
                page = try await listing(folder, url)
            } else if let rootEntries {
                self.rootEntries = nil
                page = try await readEntries(folder, rootEntries, reads)
            } else {
                page = try await readEntries(folder, folder.entryURLs(in: url, reads: reads), reads)
            }
        } catch {
            try check()
            if url.path == folder.id { throw error }
            if let failure = error as? SyncProblem, failure.code == .sourceTimeout || failure.code == .sourceBusy {
                throw failure
            }
            let code: Issue.Code = SourceFolder.isMissing(error) ? .fileMissing : .subdirectory
            batch.issues.append(Issue(stage: .directory, path: url.path, reason: error.localizedDescription,
                                      code: code, sourceID: folder.id))
            return
        }
        try check()
        folders.append(contentsOf: page.folders)
        files = page.files[...]
        batch.issues = page.errors
        for issue in page.errors {
            if let id = try store.previousPairIdentity(at: issue.path) { held.insert(id) }
        }
    }

    func noteFailure(_ file: SourceFile) throws {
        if let id = try store.previousPairIdentity(at: file.fileKey) { held.insert(id) }
    }

    private func prepare(into batch: inout FolderBatch) async throws {
        for _ in 0..<8 {
            try check()
            guard let file = files.popFirst() else { break }
            batch.observations[file.fileKey] = file.stamp
            batch.discovered += 1
            if let success = try store.receipt(file) {
                batch.processed += 1
                batch.previous += 1
                if success.stamp != file.stamp {
                    batch.skipped += 1
                    batch.issues.append(Issue(stage: .read, path: file.fileKey,
                                              reason: "已导入文件的属性发生变化，保留现有版本", code: .importedFileChanged, sourceID: file.sourceID))
                }
            } else if file.kind == .video {
                batch.videos.append(file)
            } else {
                try await analyze(file, into: &batch)
            }
        }
    }

    private func analyze(_ file: SourceFile, into batch: inout FolderBatch) async throws {
        try check()
        do {
            let item = try await analyzer.analyze(file)
            if item.info.excludedFromSources {
                batch.discovered -= 1
            } else if let id = item.info.liveID {
                pairs[id, default: []].append(item)
            } else {
                ready.append([item])
            }
        } catch let error as StorageError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch {
            let issue = Issue(stage: .read, file: file, error: error)
            if file.isMOV && (issue.code == .invalidMedia || issue.code == .videoRead) {
                batch.unreadableMovies.append((file, issue))
            } else {
                try noteFailure(file)
                batch.processed += 1
                batch.issues.append(issue)
            }
        }
    }
}
