import Foundation

// Only durable identities cross a restart. Never persist a temporary URL.
enum Intent: Codable {
    case create([SourceFile], MediaKind, PairRecord?, upgrade: PhotoUpgrade? = nil)
    case removal(PairRecord)
    case removals([PairRecord])
    case editedCopyRepair(manifest: String, confirmed: Bool)

    var kind: PendingWrite {
        if case .create = self { return .create }
        return .removal
    }

    var standaloneVideo: SourceFile? {
        guard case .create(let files, .video, nil, _) = self, files.count == 1 else { return nil }
        return files.first
    }

    func rejectedVideo(_ outcome: Outcome) -> SourceFile? {
        guard case .rejected(_, 3302) = outcome else { return nil }
        return standaloneVideo
    }

    init(_ change: Change) {
        switch change {
        case .create(let item):
            let pair = item.identity.map {
                PairRecord(identity: $0, target: "", members: item.previous.map(\.id), audio: item.audio,
                           status: .verify, replacedEdits: item.replacedEdits)
            }
            self = .create(item.files, item.photo == nil ? .video : .photo, pair, upgrade: item.upgrade)
        case .remove(let groups, _, _):
            self = .removals(groups.map(Self.removalRecord))
        }
    }

    // Keep the v1 pending JSON readable by earlier builds. Only the IDs that the
    // user reviewed are settled, even if other originals were also matched.
    private static func removalRecord(_ group: CleanupGroup) -> PairRecord {
        switch group.evidence {
        case .live(let pair, _, _): return pair
        case .photo(let upgrade, let details):
            let ids = group.old.map(\.id)
            return PairRecord(identity: "photo:" + group.target.id, target: group.target.id, members: ids,
                              audio: false, status: .verify, candidateIDs: ids, details: details, upgrade: upgrade)
        }
    }
}

extension Store {
    func begin(_ intent: Intent) throws {
        try execute("INSERT INTO pending(slot, operation) VALUES(1,?)", [.blob(try JSONEncoder().encode(intent))])
    }

    func previouslyRejected(_ file: SourceFile) throws -> Bool {
        var rejected = false
        try execute("""
            SELECT 1 FROM analysis WHERE key=? AND representation='original'
            AND kind='videoRejection' AND revision=? AND rule='photos-3302-v1'
            """, [.text(file.fileKey), .text(file.stamp)]) { _ in rejected = true }
        return rejected
    }

    func reject(video: SourceFile?) throws {
        try transaction {
            try excludeRepair()
            if let video {
                try execute("""
                    INSERT OR REPLACE INTO analysis(key,representation,kind,revision,rule)
                    VALUES(?,'original','videoRejection',?,'photos-3302-v1')
                    """, [.text(video.fileKey), .text(video.stamp)])
            }
            try execute("DELETE FROM pending")
        }
    }

    func bind(_ id: String) throws {
        try execute("UPDATE pending SET placeholder=? WHERE slot=1", [.text(id)])
    }

    func pending() throws -> (Intent, String?)? {
        var result: (Intent, String?)?
        try execute("SELECT operation,placeholder FROM pending") {
            result = (try JSONDecoder().decode(Intent.self, from: $0.data(0) ?? Data()), $0.text(1))
        }
        return result
    }

    private func excludeRepair() throws {
        if case .editedCopyRepair? = try pending()?.0 {
            throw StorageError("编辑版修复尚未结算")
        }
    }

    func confirm(_ intent: Intent, id: String?) throws {
        try transaction {
            try excludeRepair()
            switch intent {
            case let .create(files, _, record, upgrade):
                guard let id, !id.isEmpty else { throw StorageError("等待“照片”确认目标") }
                for file in files {
                    try execute("""
                        INSERT INTO files VALUES(?,?,?,NULL,?,?)
                        ON CONFLICT DO UPDATE SET successID=excluded.successID,successStamp=excluded.successStamp,
                            stamp=excluded.stamp,skipReason=NULL WHERE successID IS NULL
                        """, [.text(file.sourceID), .text(file.relativePath), .text(file.stamp), .text(id), .text(file.stamp)])
                    if file.kind == .video {
                        try execute("DELETE FROM analysis WHERE key=? AND kind='videoRejection'", [.text(file.fileKey)])
                    }
                }
                if let upgrade { try saveUpgrade(upgrade, target: id) }
                if var pair = record {
                    pair.target = id
                    try save(pair)
                }
            case .editedCopyRepair: throw StorageError("仅可由修复工具结算")
            case .removal(let pair): try confirmRemoval([pair])
            case .removals(let pairs): try confirmRemoval(pairs)
            }
            try execute("DELETE FROM pending")
        }
    }

    private func confirmRemoval(_ pairs: [PairRecord]) throws {
        for var pair in pairs {
            if var upgrade = pair.upgrade {
                for id in pair.members { upgrade.old[id] = nil }
                try saveUpgrade(upgrade, target: pair.target)
            } else {
                pair.confirmRemoval()
                try save(pair)
            }
        }
        if let sample = try setting("catalogIDs") {
            let retained = Set(sample.components(separatedBy: "\n")).subtracting(pairs.flatMap(\.members))
            try set("catalogIDs", retained.union(pairs.map(\.target)).prefix(16).joined(separator: "\n"))
        }
    }
}

final class LibraryWriter {
    let store: Store
    let library: PhotoLibrary
    let reads: SourceReads
    private let timeout: Duration
    private let retryRejectedVideos: Bool
    var lateSettlement: ((Intent, Outcome) -> Void)?
    var submittedRemoval: () -> Void = {}
    private(set) var imports = [String: Int]()
    private(set) var recovered = 0
    private(set) var targets = Set<String>()

    init(_ store: Store, _ library: PhotoLibrary, reads: SourceReads = SourceReads(), timeout: Duration = .seconds(60),
         retryRejectedVideos: Bool = false) {
        self.store = store
        self.library = library
        self.reads = reads
        self.timeout = timeout
        self.retryRejectedVideos = retryRejectedVideos
    }

    func create(_ upload: Import, allowed: @escaping () -> Bool) async throws -> Asset {
        for file in upload.files {
            do { try await reads.validate(file) }
            catch let problem as SyncProblem where problem.code == .sourceBusy || problem.code == .fileBusy { throw problem }
            catch {
                try SyncInterrupted.propagate(error)
                throw Issue(stage: .read, file: file, error: error)
            }
        }
        switch try await submit(.create(upload), allowed: allowed) {
        case .unknown: throw SyncInterrupted.uncertain
        case .sourceFailure(let issue): throw issue
        case .rejected(let message, _): throw SyncProblem(message)
        case .saved(let id):
            // The local receipt has committed, even if the following lookup or verification fails.
            for file in upload.files { imports[file.sourceID, default: 0] += 1 }
            if let id { targets.insert(id) }
            guard let id, let target = try await library.lookup(id) else { throw SyncInterrupted.libraryChanged(nil) }
            // PhotoKit copies asynchronously. If a source changed, retain the receipt but
            // let the next catalog pass index the actual asset instead of borrowing its input.
            for file in upload.files {
                let part: Part = target.live && file.kind == .video ? .motion : .original
                if let length = target.resourceSizes[part], length != file.byteCount {
                    throw SyncInterrupted.libraryChanged(nil)
                }
                do { try await reads.validate(file) }
                catch is CancellationError { throw CancellationError() }
                catch { throw SyncInterrupted.libraryChanged(Issue(stage: .read, file: file, error: error)) }
            }
            try store.transaction {
                for file in upload.files {
                    try store.confirmContent(file.fileKey, version: file.stamp)
                }
            }
            return target
        }
    }

    func submit(_ change: Change, allowed: @escaping () -> Bool = { true }) async throws -> Outcome {
        guard allowed(), !Task.isCancelled else { throw CancellationError() }
        if case .remove(let groups, _, let confirmed) = change {
            try CleanupGroup.validate(groups, confirmingEdits: confirmed)
        }
        let intent = Intent(change)
        guard store.acquireWrite() else { return .unknown }
        do {
            guard try store.pending() == nil else {
                store.releaseWrite()
                return .unknown
            }
            // Check only standalone creates, after deduplication and Live Photo pairing.
            if !retryRejectedVideos, let video = intent.standaloneVideo, try store.previouslyRejected(video) {
                throw Self.videoRejection(.videoPreviouslyRejected)
            }
            try store.begin(intent)
        } catch {
            store.releaseWrite()
            throw error
        }

        // Only the caller times out. The physical task still owns its resources,
        // store and exclusive writer until PhotoKit actually finishes.
        let outcome: Outcome = try await withCheckedThrowingContinuation { continuation in
            let reply = Reply(continuation)
            let timer = Task.detached { [timeout] in
                try await Task.sleep(for: timeout)
                reply.send(.success(.unknown))
            }
            Task.detached { [store, library, lateSettlement, submittedRemoval] in
                let outcome = await library.perform(change, allowed: { reply.waiting && allowed() },
                                                    bind: store.bind, submittedRemoval: {
                    store.markRemovalSubmitted()
                    submittedRemoval()
                })
                let result = Result {
                    switch outcome {
                    case .saved(let id): try store.confirm(intent, id: id)
                    case .rejected, .sourceFailure: try store.reject(video: intent.rejectedVideo(outcome))
                    case .unknown: break
                    }
                    return outcome
                }
                timer.cancel()
                store.releaseWrite()
                if !reply.send(result), case .success(let settled) = result, settled != .unknown {
                    lateSettlement?(intent, settled)
                }
            }
        }
        if intent.rejectedVideo(outcome) != nil { throw Self.videoRejection(.videoRejected) }
        return outcome
    }

    private static func videoRejection(_ code: Issue.Code) -> SyncProblem {
        SyncProblem("此视频未通过 Photos 验证（3302）。文件变化后自动重试，也可点「立即扫描」重试。", code: code)
    }

    func reconcile(_ assets: [Asset]) throws -> Bool {
        guard store.acquireWrite() else { return false }
        defer { store.releaseWrite() }
        guard let (intent, placeholder) = try store.pending() else { return true }
        guard case let .create(files, kind, pair, _) = intent, let placeholder,
              assets.contains(where: { $0.id == placeholder && $0.kind == kind && $0.live == (pair != nil) }) else {
            return false
        }
        try store.confirm(intent, id: placeholder)
        recovered += files.count
        return true
    }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Error>?
        var waiting: Bool { lock.withLock { continuation != nil } }
        init(_ continuation: CheckedContinuation<Outcome, Error>) { self.continuation = continuation }

        @discardableResult
        func send(_ result: Result<Outcome, Error>) -> Bool {
            let receiver = lock.withLock {
                let receiver = continuation
                continuation = nil
                return receiver
            }
            guard let receiver else { return false }
            receiver.resume(with: result)
            return true
        }
    }
}
