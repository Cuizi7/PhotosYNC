import Foundation

final class SyncLog: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()

    init(folder: URL) { self.folder = folder }

    func append(_ result: ProgressSnapshot, round: String, elapsed: TimeInterval) throws {
        let event: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "round": round, "seconds": elapsed, "state": result.phase.rawValue,
            "checked": result.checked, "processed": result.processed, "imported": result.imported,
            "skipped": result.skipped, "retired": result.retired, "retry": result.retryCount,
            "decisions": result.decisions,
            "errors": Dictionary(grouping: result.issues, by: { $0.stage.rawValue }).mapValues(\.count)
        ]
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
