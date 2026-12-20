import Foundation

final class SyncLog: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()

    init(folder: URL) { self.folder = folder }

    func append(_ result: RoundResult, round: String, elapsed: TimeInterval, trigger: Trigger = .manual) throws {
        var bySource = [String: [String: Int]]()
        for issue in result.issues {
            if let id = issue.sourceID { bySource[id, default: [:]][issue.diagnosticKey, default: 0] += 1 }
        }
        let sources: [[String: Any]] = result.sources.enumerated().map { slot, progress in
            ["slot": slot + 1, "state": progress.state.rawValue, "discovered": progress.discovered,
             "processed": progress.processed, "previous": progress.previous, "imported": progress.imported,
             "skipped": progress.skipped, "reasons": bySource[progress.sourceID] ?? [:]]
        }
        var event: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "libraryChanges": ["refreshed": result.libraryChanges.refreshed,
                               "disappeared": result.libraryChanges.disappeared,
                               "deferred": result.libraryChanges.deferred],
            "round": round, "seconds": elapsed, "state": result.phase.rawValue,
            "event": "round", "trigger": trigger.rawValue, "sources": sources,
            "checked": result.checked, "processed": result.processed, "imported": result.imported,
            "skipped": result.skipped, "retired": result.retired, "retry": result.retryCount,
            "discovered": result.discovered, "targets": result.targets, "recovered": result.recovered,
            "cleanup": result.cleanupCount,
            "limited": result.limited, "conflicts": result.conflicts,
            "previous": result.previous,
            "reasons": Dictionary(grouping: result.issues, by: \.diagnosticKey).mapValues(\.count),
            "decisions": result.decisions,
            "errors": Dictionary(grouping: result.issues, by: { $0.stage.rawValue }).mapValues(\.count)
        ]
        event["pending"] = result.pending?.rawValue
        event["blockedStage"] = result.blockedStage?.rawValue
        try write(event)
    }

    func settled(_ intent: Intent, outcome: Outcome, round: String) throws {
        let saved: Bool
        switch outcome {
        case .saved: saved = true
        case .rejected, .sourceFailure: saved = false
        case .unknown: return
        }
        let inputs: Int, retired: Int
        switch intent {
        case .create(let files, _, _, _): (inputs, retired) = (files.count, 0)
        case .removals(let records): (inputs, retired) = (0, records.reduce(0) { $0 + $1.members.count })
        }
        var event: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()), "event": "lateSettlement",
            "round": round, "operation": intent.kind.rawValue, "result": saved ? "saved" : "rejected",
            "imported": saved ? inputs : 0, "retired": saved ? retired : 0,
            "targets": saved && intent.kind == .create ? 1 : 0
        ]
        if intent.rejectedVideo(outcome) != nil { event["reason"] = Issue.Code.videoRejected.rawValue }
        try write(event)
    }

    private func write(_ event: [String: Any]) throws {
        var bytes = try JSONSerialization.data(withJSONObject: event, options: .sortedKeys)
        bytes.append(10)
        try lock.withLock {
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("sync.jsonl")
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size >= 2 << 20 {
                let older = folder.appendingPathComponent("previous.jsonl")
                if manager.fileExists(atPath: older.path) { try manager.removeItem(at: older) }
                try manager.moveItem(at: file, to: older)
            }
            if !manager.fileExists(atPath: file.path) { try bytes.write(to: file, options: .atomic); return }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
        }
    }
}
