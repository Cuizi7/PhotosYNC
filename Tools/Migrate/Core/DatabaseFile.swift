import Darwin
import Foundation
import SQLite3

// The app takes exactly this lock for its whole lifetime. Keep it through
// SQLite's final commit and never exchange a live WAL with another database.
final class MigrationLock {
    private let fd: Int32
    init(_ url: URL) throws {
        fd = open(url.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StorageError("数据库正被使用，请先退出 PhotosYNC") }
    }
    deinit { close(fd) }
}

final class DatabaseFile {
    let connection: OpaquePointer

    init(_ url: URL, writable: Bool = false) throws {
        var file: OpaquePointer?
        var flags = writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        guard let base = realpath(url.deletingLastPathComponent().path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(base) }
        var path = String(cString: base) + "/" + url.lastPathComponent
        // A standalone SQLite backup may retain WAL mode without either
        // sidecar. Open that frozen image without creating a journal. Never
        // ignore WAL or rollback pages if they exist (including hot journals).
        if !writable && ["-wal", "-shm", "-journal"].allSatisfy({ suffix in
            var st = stat()
            return lstat(path + suffix, &st) == -1 && errno == ENOENT
        }) {
            flags |= SQLITE_OPEN_URI
            path = URL(fileURLWithPath: path, isDirectory: false).absoluteString + "?immutable=1"
        }
        guard sqlite3_open_v2(path, &file, flags | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let file else {
            let detail = String(cString: sqlite3_errmsg(file))
            sqlite3_close(file)
            throw StorageError("无法打开迁移数据库 \(url.lastPathComponent)，\(detail)")
        }
        connection = file
        sqlite3_busy_timeout(file, 2000)
    }

    deinit { sqlite3_close(connection) }

    func scalar(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0)
        else { throw StorageError(String(cString: sqlite3_errmsg(connection))) }
        return String(cString: value)
    }

    func validate(version: Int) throws {
        guard try scalar("PRAGMA user_version") == String(version),
              try scalar("PRAGMA quick_check") == "ok",
              try scalar("SELECT count(*) FROM pending") == "0" else {
            throw StorageError("数据库版本、完整性或未决操作检查未通过")
        }
        if version == 1 {
            guard try scalar("PRAGMA application_id") == "0",
                  try scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('sources','files','analysis','pairs','settings','pending')") == "6"
            else { throw StorageError("不是支持的旧库") }
        }
    }

    static func requireUnused(_ url: URL) throws {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var status = stat()
            guard lstat(url.path + suffix, &status) != 0 && errno == ENOENT else {
                throw StorageError("输出路径或关联文件已存在")
            }
        }
    }

    // sqlite3_backup includes committed WAL pages. A failed backup rolls
    // back the destination; the source is never opened with CREATE.
    func snapshot(to output: URL) throws {
        try Self.requireUnused(output)
        let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StorageError("无法创建独立备份") }
        close(fd)
        let backup = try DatabaseFile(output, writable: true)
        try backup.replace(with: self)
        guard try backup.scalar("PRAGMA quick_check") == "ok" else { throw StorageError("备份核验失败") }
    }

    func replace(with source: DatabaseFile) throws {
        guard let transfer = sqlite3_backup_init(connection, "main", source.connection, "main") else {
            throw StorageError(String(cString: sqlite3_errmsg(connection)))
        }
        let result = sqlite3_backup_step(transfer, -1)
        let finish = sqlite3_backup_finish(transfer)
        guard result == SQLITE_DONE, finish == SQLITE_OK else {
            throw StorageError("SQLite 复制未完成，请保留原库核查")
        }
    }

    // Empty read sidecars may be created and removed by SQLite. Only a
    // nonempty WAL can contain changes beyond the main database image.
    static func identity(_ url: URL) throws -> [ContentID] {
        var ids = [try Resource(url).contentID()]
        let wal = URL(fileURLWithPath: url.path + "-wal")
        var status = stat()
        if lstat(wal.path, &status) == 0 {
            if status.st_size > 0 { ids.append(try Resource(wal).contentID()) }
        } else if errno != ENOENT { throw POSIXError(.EIO) }
        return ids
    }
}
