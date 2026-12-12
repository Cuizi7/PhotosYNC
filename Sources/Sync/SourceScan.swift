import Foundation

// One physical read per root. The worker owns the slot until it actually
// returns. Timing out the consumer never creates a replacement worker.
final class SourceReads: @unchecked Sendable {
    private let lock = NSLock()
    private var activity = [String: TimeInterval]()
    let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.clock = clock }

    var occupied: Int { lock.withLock { activity.count } }
    func progressed(_ root: String) { lock.withLock { activity[root] = clock() } }

    func perform<T>(_ root: String, operation: @escaping () async throws -> T) async throws -> T {
        let acquired = lock.withLock {
            guard activity[root] == nil, activity.count < 4 else { return false }
            activity[root] = clock()
            return true
        }
        guard acquired else { throw SyncProblem("等待上次目录读取结束") }

        let (stream, continuation) = AsyncStream<Result<T, Error>>.makeStream()
        let worker = Task.detached(priority: .utility) { [self] in
            let result: Result<T, Error>
            do { result = .success(try await operation()) }
            catch { result = .failure(error) }
            lock.withLock { activity[root] = nil }
            continuation.yield(result)
            continuation.finish()
        }
        let timeout = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                let overdue = lock.withLock { activity[root].map { clock() - $0 >= 30 } ?? false }
                if overdue {
                    continuation.yield(.failure(SyncProblem("来源读取超时，等待恢复")))
                    continuation.finish()
                    return
                }
            }
        }
        defer { timeout.cancel(); worker.cancel() }
        for await value in stream { return try value.get() }
        throw CancellationError()
    }
}

struct FolderBatch {
    var discovered = 0
    var processed = 0
    var skipped = 0
    var issues = [Issue]()
    var jobs = [[Candidate]]()
}

final class SourceScan {
    let folder: SourceFolder
    private let store: Store
    private let encoder: VisualEncoder
    private let budget: Int
    private let reads: SourceReads
    private let listing: (SourceFolder, URL) async throws -> DirectoryPage
    private let allowed: () -> Bool
    private var folders: [URL]
    private var jobs = [[Candidate]]()

    init(_ folder: SourceFolder, round: SyncRound) {
        self.folder = folder
        folders = [folder.root]
        store = round.store
        encoder = round.index.encoder
        budget = round.index.budget
        allowed = round.allowed
        reads = round.reads
        listing = round.listing
    }

    func next() async throws -> FolderBatch? {
        if folders.isEmpty && jobs.isEmpty { return nil }
        return try await reads.perform(folder.id) { [self] in
            try check()
            var batch = FolderBatch()
            if jobs.isEmpty, let url = folders.popLast() { try await discover(url, into: &batch) }
            while batch.jobs.count < 8, let group = jobs.popLast() {
                var prepared: [Candidate] = []
                do {
                    for var input in group {
                        try check()
                        let file = input.file
                        try file.validate()
                        if file.kind == .photo {
                            let prior = try store.cached(file.fileKey, part: .original, version: file.stamp)
                            if prior.visualReady {
                                input.analysis.print = prior.previous
                            } else {
                                if prior.limitedAt >= budget { throw MediaError.overBudget }
                                do {
                                    input.analysis.print = try await encoder.encode(file.url, budget: budget, previous: prior.previous)
                                } catch MediaError.unavailable {
                                    input.needsModel = true
                                } catch MediaError.overBudget {
                                    try check()
                                    try store.noteLimit(budget, key: file.fileKey, part: .original, version: file.stamp)
                                    throw MediaError.overBudget
                                }
                            }
                        }
                        try file.validate()
                        prepared.append(input)
                        reads.progressed(folder.id)
                    }
                    batch.jobs.append(prepared)
                } catch let e as StorageError { throw e }
                catch is CancellationError { throw CancellationError() }
                catch {
                    batch.processed += group.count
                    batch.issues.append(Issue(stage: .read, path: group[prepared.count].file.fileKey, reason: error.localizedDescription))
                }
            }
            try check()
            return batch
        }
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func discover(_ url: URL, into batch: inout FolderBatch) async throws {
        let page: DirectoryPage
        do { page = try await listing(folder, url) }
        catch {
            try check()
            if url.path == folder.id { throw error }
            _ = try await listing(folder, folder.root)
            batch.issues.append(Issue(stage: .directory, path: url.path, reason: error.localizedDescription))
            return
        }
        try check()
        folders.append(contentsOf: page.folders)
        batch.discovered = page.files.count
        batch.issues = page.errors.map { Issue(stage: .read, path: $0.key, reason: $0.value) }
        var live = [String: [Candidate]]()
        for file in page.files {
            try check()
            reads.progressed(folder.id)
            if let success = try store.receipt(file) {
                batch.processed += 1
                if success.stamp != file.stamp {
                    batch.skipped += 1
                    batch.issues.append(Issue(stage: .read, path: file.fileKey, reason: "已导入文件的属性发生变化，保留现有版本"))
                }
                continue
            }
            do {
                let cached = try store.cached(file.fileKey, part: .original, version: file.stamp)
                let info: MediaInfo
                if let known = cached.info { info = known }
                else {
                    try file.validate()
                    info = try await Media.inspect(file.url, kind: file.kind)
                    try file.validate()
                }
                let item = Candidate(file: file, analysis: Analysis(info: info))
                if let id = info.liveID { live[id, default: []].append(item) }
                else { jobs.append([item]) }
            } catch let e as StorageError { throw e }
            catch is CancellationError { throw CancellationError() }
            catch {
                batch.processed += 1
                batch.issues.append(Issue(stage: .read, path: file.fileKey, reason: error.localizedDescription))
            }
        }
        jobs.append(contentsOf: live.values)
        if !batch.issues.isEmpty || (batch.processed > 0 && jobs.isEmpty) {
            try folder.check()
        }
    }
}
