import Foundation

// A timed-out operation still owns its physical slot and path. Other files
// can use an available slot, even if they are on the same mounted volume.
final class SourceReads: @unchecked Sendable {
    enum Operation { case attributes, metadata, content, pixels, comparison, validation }

    private struct Failure {
        let operation: Operation
        let stamp: String?
        let retry: ContinuousClock.Instant
        let delay: Duration
        let missing: Bool
    }

    private struct Activity {
        let since: TimeInterval
        var limit: TimeInterval = 30
        func overdue(at now: TimeInterval) -> Bool { now - since >= limit }
    }

    private let lock = NSLock()
    private var activity = [String: Activity]()
    // Attribute reads can fail on an unmounted volume while the same file
    // already has a content retry deadline. Keep that deadline until the probe.
    private var failures = [String: (current: Failure, prior: Failure?)]()
    // Sleep advances the retry deadline, but does not count as a stalled read.
    private let awakeNow: () -> TimeInterval
    private let retryNow: () -> ContinuousClock.Instant
    let openImage: (SourceFile, @escaping () -> Void) throws -> Resource

    init(awakeNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         retryNow: @escaping () -> ContinuousClock.Instant = { .now },
         openImage: @escaping (SourceFile, @escaping () -> Void) throws -> Resource = SourceReads.openSourceImage) {
        self.awakeNow = awakeNow
        self.retryNow = retryNow
        self.openImage = openImage
    }

    private func progressed(_ key: String) {
        lock.withLock { if activity[key] != nil { activity[key] = Activity(since: awakeNow()) } }
    }

    // AVFoundation reports no progress until the precise scan returns its first track.
    func beginPreciseTiming(_ file: SourceFile) {
        lock.withLock {
            if activity[file.fileKey] != nil { activity[file.fileKey] = Activity(since: awakeNow(), limit: 120) }
        }
    }

    func perform<T>(_ root: String, operation: @escaping () async throws -> T) async throws -> T {
        try await read(root, key: root, operation: operation)
    }

    func directory<T>(_ root: String, at path: String,
                      _ list: @escaping (@escaping () -> Void) throws -> T) async throws -> T {
        let operation = { [self] in try list { self.progressed(path) } }
        if path == root { return try await perform(root, operation: operation) }
        return try await attributes(root, at: path, operation)
    }

    func attributes<T>(_ root: String, at path: String, _ inspect: @escaping () throws -> T) async throws -> T {
        try await attempt(.attributes, root: root, key: path, stamp: nil, operation: inspect)
    }

    func validate(_ file: SourceFile) async throws {
        try await attempt(.validation, root: file.sourceID, key: file.fileKey, stamp: file.stamp) {
            try file.validate()
        }
    }

    func perform<T>(_ file: SourceFile, for purpose: Operation,
                    _ operation: @escaping (@escaping () -> Void) async throws -> T) async throws -> T {
        try await attempt(purpose, root: file.sourceID, key: file.fileKey, stamp: file.stamp) { [self] in
            try Task.checkCancellation()
            try file.validate()
            try Task.checkCancellation()
            let result = try await operation { self.progressed(file.fileKey) }
            try Task.checkCancellation()
            try file.validate()
            return result
        }
    }

    // Only success in the failing operation or a new version clears a delay.
    // An attribute lookup has no version and never settles a content failure.
    private func attempt<T>(_ purpose: Operation, root: String, key: String, stamp: String?,
                            operation: @escaping () async throws -> T) async throws -> T {
        let prior = lock.withLock { failures[key]?.current }
        let now = retryNow()
        // Checking a cached digest's file version does not retry a failed parser.
        let validatingDigest = purpose == .validation && prior?.operation == .metadata
        if let prior, prior.stamp == stamp, prior.retry > now, !validatingDigest {
            let minutes = Int(ceil((prior.retry - now) / .seconds(60)))
            let hint = stamp == nil ? "暂时无法读取文件属性" : "文件读取失败"
            let change = stamp == nil ? "" : "，文件变化后可提前重试"
            throw SyncProblem("\(hint)，约 \(minutes) 分钟后可重试\(change)", code: .fileBackoff)
        }
        do {
            let value = try await read(root, key: key, operation: operation)
            if let prior, prior.operation == purpose || (stamp != nil && stamp != prior.stamp) {
                _ = lock.withLock { failures.removeValue(forKey: key) }
            }
            return value
        } catch is CancellationError { throw CancellationError() }
        catch let issue as Issue where issue.sourceID == nil { throw issue }
        catch let error as MediaError where error != .invalid { throw error }
        catch let error as SyncProblem where error.code == .sourceBusy || error.code == .fileBusy { throw error }
        catch {
            let delay: Duration
            if let prior, prior.stamp == stamp { delay = min(prior.delay * 2, .seconds(4 * 3600)) }
            else { delay = .seconds(1800) }
            let failure = Failure(operation: purpose, stamp: stamp, retry: retryNow() + delay, delay: delay,
                                  missing: SourceFolder.isMissing(error))
            lock.withLock { failures[key] = (failure, failure.missing ? prior : nil) }
            throw error
        }
    }

    // Only a fresh missing-file error followed by a confirmed missing root qualifies.
    func discardDisconnectedRead(_ path: String) {
        lock.withLock {
            guard let attempt = failures[path], attempt.current.missing else { return }
            failures[path] = attempt.prior.map { ($0, nil) }
        }
    }

    private func acquire(_ root: String, key: String) throws -> Bool {
        try lock.withLock {
            guard activity[root] == nil else { throw SyncProblem("等待上次目录读取结束", code: .sourceBusy) }
            guard activity[key] == nil else { throw SyncProblem("等待上次文件读取结束", code: .fileBusy) }
            let now = awakeNow()
            if activity.count >= 4 {
                guard activity.values.contains(where: { !$0.overdue(at: now) }) else {
                    throw SyncProblem("等待仍未返回的读取结束", code: .sourceBusy)
                }
                return false
            }
            activity[key] = Activity(since: now)
            return true
        }
    }

    private func read<T>(_ root: String, key: String, operation: @escaping () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        while try !acquire(root, key: key) { try await Task.sleep(for: .milliseconds(40)) }
        let (stream, continuation) = AsyncStream<Result<T, Error>>.makeStream()
        let worker = Task.detached(priority: .utility) { [self] in
            let result: Result<T, Error>
            do { result = .success(try await operation()) }
            catch { result = .failure(error) }
            lock.withLock { activity[key] = nil }
            continuation.yield(result)
            continuation.finish()
        }
        let timeout = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                let limit = lock.withLock { () -> TimeInterval? in
                    guard let read = activity[key], read.overdue(at: awakeNow()) else { return nil }
                    return read.limit
                }
                if let limit {
                    let problem = key == root ? SyncProblem("目录读取超时，稍后重试", code: .sourceTimeout)
                        : SyncProblem("文件读取 \(Int(limit)) 秒无进展，已暂缓此文件", code: .fileTimeout)
                    continuation.yield(.failure(problem))
                    continuation.finish()
                    return
                }
            }
        }
        defer { timeout.cancel(); worker.cancel() }
        for await value in stream { return try value.get() }
        throw CancellationError()
    }

    // Reading an SMB image inside ImageIO hides byte progress and can hold
    // the only encoder. Use one temporary input for both metadata and pixels.
    private static func openSourceImage(_ file: SourceFile, _ progress: @escaping () -> Void) throws -> Resource {
        if try file.url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true {
            return Resource(file.url)
        }
        return try copyImage(file, progress: progress)
    }

    static func copyImage(_ file: SourceFile, space: TemporarySpace = .shared, progress: () -> Void) throws -> Resource {
        let source = open(file.url.path, O_RDONLY | O_NOFOLLOW)
        guard source >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
        defer { try? input.close() }
        var attributes = stat()
        guard fstat(source, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else { throw MediaError.invalid }
        let size = Int(attributes.st_size)
        // The temporary budget is not an import size limit.
        guard size <= space.limit else { return Resource(file.url) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(file.url.pathExtension)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var held = 0
        let local = Resource(url, named: file.name) {
            try? FileManager.default.removeItem(at: url)
            space.release(held)
        }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: min(1 << 20, remaining)), !chunk.isEmpty else {
                throw SyncProblem("来源文件在读取期间被截断")
            }
            try Task.checkCancellation()
            try space.reserve(chunk.count, heldByRequest: held)
            held += chunk.count
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
            progress()
        }
        try output.close()
        return local
    }
}
