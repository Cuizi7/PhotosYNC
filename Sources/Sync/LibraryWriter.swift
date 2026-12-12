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
                pair.status = .complete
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
    private let lock = NSLock()
    private var active = false

    init(_ store: Store, _ library: PhotoLibrary) {
        self.store = store
        self.library = library
    }

    func create(_ upload: Import, allowed: @escaping () -> Bool) async throws -> Asset {
        for file in upload.files { try file.validate() }
        switch try await submit(.create(upload), allowed: allowed) {
        case .unknown: throw SyncInterrupted.uncertain
        case .rejected(let message): throw SyncProblem(message)
        case .saved(let id):
            guard let id, let target = try await library.lookup(id) else { throw SyncInterrupted.libraryChanged }
            return target
        }
    }

    func submit(_ change: Change, allowed: @escaping () -> Bool = { true }) async throws -> Outcome {
        let admitted = lock.withLock {
            guard !active else { return false }
            active = true
            return true
        }
        guard admitted else { return .unknown }
        defer { lock.withLock { active = false } }
        guard allowed(), !Task.isCancelled else { throw CancellationError() }
        guard try store.pending() == nil else { return .unknown }
        try store.begin(change)
        let outcome = await library.perform(change, allowed: allowed, bind: store.bind)
        // Cancellation cannot invalidate a completed external side effect.
        switch outcome {
        case .saved(let id):
            try store.confirm(Intent(change), id: id)
        case .rejected:
            try store.execute("DELETE FROM pending")
        case .unknown: break
        }
        return outcome
    }

    func reconcile(_ assets: [Asset]) throws -> Bool {
        try lock.withLock {
            guard !active else { return false }
            guard let (intent, placeholder) = try store.pending() else { return true }
            guard case let .create(_, kind, pair) = intent, let placeholder,
                  assets.contains(where: { $0.id == placeholder && $0.kind == kind && $0.live == (pair != nil) }) else {
                return false
            }
            try store.confirm(intent, id: placeholder)
            return true
        }
    }
}
