import Foundation
import SQLite3

enum RepairBackup {
    // A plain copy of records.sqlite can miss committed pages in the WAL.
    static func create(from source: URL, at destination: URL) throws {
        let fd = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        try requireRepair(fd >= 0, "无法创建新备份，已有备份不会覆盖")
        close(fd)
        var input, output: OpaquePointer?
        defer { sqlite3_close(input); sqlite3_close(output) }
        guard sqlite3_open_v2(source.path, &input, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let backup = sqlite3_backup_init(output, "main", input, "main") else {
            throw StorageError("无法初始化 SQLite 备份")
        }
        let result = sqlite3_backup_step(backup, -1)
        let final = sqlite3_backup_finish(backup)
        try requireRepair(result == SQLITE_DONE && final == SQLITE_OK, "数据库备份未完成")
        // The backup inherits the source header's WAL bit. Make this new file
        // self-contained before opening it read-only, without touching the source.
        try requireRepair(sqlite3_exec(output, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK,
                          "无法将备份写成独立文件")
        let snapshot = try Store(at: destination, access: .readOnly)
        var checks = [String]()
        try snapshot.execute("PRAGMA integrity_check") { checks.append($0.text(0) ?? "") }
        try requireRepair(checks == ["ok"], "备份完整性检查失败")
    }
}
