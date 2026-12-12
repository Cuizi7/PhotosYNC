import Foundation

// Only durable identities cross a restart. Never persist a temporary URL.
enum Intent: Codable {
    case create([SourceFile], MediaKind, PairRecord?)
    case removal(PairRecord)

    init(_ change: Change) {
        switch change {
        case .create(let item):
            let pair = item.identity.map {
                PairRecord(identity: $0, target: "", members: item.previous.map(\.id), audio: item.audio, status: .verify)
            }
            self = .create(item.files, item.photo == nil ? .video : .photo, pair)
        case .remove(_, _, let pair):
            self = .removal(pair)
        }
    }
}

extension Store {
    func begin(_ change: Change) throws {
        try execute("INSERT INTO pending(slot, operation) VALUES(1,?)", [.blob(try JSONEncoder().encode(Intent(change)))])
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

    func confirm(_ intent: Intent, id: String?) throws {
        try transaction {
            switch intent {
            case let .create(files, _, record):
                guard let id, !id.isEmpty else { throw StorageError("等待“照片”确认目标") }
                for file in files {
                    try execute("""
                        INSERT INTO files VALUES(?,?,?,NULL,?,?)
                        ON CONFLICT DO UPDATE SET successID=excluded.successID,successStamp=excluded.successStamp,
                            stamp=excluded.stamp,skipReason=NULL WHERE successID IS NULL
                        """, [.text(file.sourceID), .text(file.relativePath), .text(file.stamp), .text(id), .text(file.stamp)])
                }
                if var pair = record {
                    pair.target = id
                    try save(pair)
                }
            case .removal(var pair):
                if pair.status != .retained { pair.status = .complete }
                try save(pair)
                if let sample = try setting("catalogIDs") {
                    let retained = Set(sample.components(separatedBy: "\n")).subtracting(pair.members)
                    try set("catalogIDs", retained.union([pair.target]).prefix(16).joined(separator: "\n"))
                }
            }
            try execute("DELETE FROM pending")
        }
    }
}

final class LibraryWriter {
    let store: Store
    let library: PhotoLibrary
    let reads: SourceReads
    private let timeout: Duration

    init(_ store: Store, _ library: PhotoLibrary, reads: SourceReads = SourceReads(), timeout: Duration = .seconds(60)) {
        self.store = store
        self.library = library
        self.reads = reads
        self.timeout = timeout
    }

    func create(_ upload: Import, allowed: @escaping () -> Bool) async throws -> Asset {
        for file in upload.files {
            try await reads.perform(file.sourceID) { try file.validate() }
        }
        switch try await submit(.create(upload), allowed: allowed) {
        case .unknown: throw SyncInterrupted.uncertain
        case .rejected(let message): throw SyncProblem(message)
        case .saved(let id):
            guard let id, let target = try await library.lookup(id) else { throw SyncInterrupted.libraryChanged }
            return target
        }
    }

    func submit(_ change: Change, allowed: @escaping () -> Bool = { true }) async throws -> Outcome {
        guard allowed(), !Task.isCancelled else { throw CancellationError() }
        guard store.acquireWrite() else { return .unknown }
        do {
            guard try store.pending() == nil else {
                store.releaseWrite()
                return .unknown
            }
            try store.begin(change)
        } catch {
            store.releaseWrite()
            throw error
        }

        // Only the caller times out. The physical task still owns its resources,
        // store and exclusive writer until PhotoKit actually finishes.
        return try await withCheckedThrowingContinuation { continuation in
            let reply = Reply(continuation)
            let timer = Task.detached { [timeout] in
                try await Task.sleep(for: timeout)
                reply.send(.success(.unknown))
            }
            Task.detached { [store, library] in
                let outcome = await library.perform(change, allowed: { reply.waiting && allowed() }, bind: store.bind)
                let result = Result {
                    switch outcome {
                    case .saved(let id): try store.confirm(Intent(change), id: id)
                    case .rejected: try store.execute("DELETE FROM pending")
                    case .unknown: break
                    }
                    return outcome
                }
                timer.cancel()
                store.releaseWrite()
                reply.send(result)
            }
        }
    }

    func reconcile(_ assets: [Asset]) throws -> Bool {
        guard store.acquireWrite() else { return false }
        defer { store.releaseWrite() }
        guard let (intent, placeholder) = try store.pending() else { return true }
        guard case let .create(_, kind, pair) = intent, let placeholder,
              assets.contains(where: { $0.id == placeholder && $0.kind == kind && $0.live == (pair != nil) }) else {
            return false
        }
        try store.confirm(intent, id: placeholder)
        return true
    }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Error>?
        var waiting: Bool { lock.withLock { continuation != nil } }
        init(_ continuation: CheckedContinuation<Outcome, Error>) { self.continuation = continuation }

        func send(_ result: Result<Outcome, Error>) {
            let receiver = lock.withLock {
                let receiver = continuation
                continuation = nil
                return receiver
            }
            receiver?.resume(with: result)
        }
    }
}
