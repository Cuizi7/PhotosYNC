import Foundation
import SQLite3

struct StorageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// A synchronous transaction never waits on a NAS or on PhotoKit. The system
// change block can bind its placeholder while the submitting task is suspended.
final class Store: @unchecked Sendable {
    private let db: OpaquePointer
    private let ownership: Int32
    private let onClose: () -> Void
    private let lock = NSRecursiveLock()
    private var statements: [String: OpaquePointer] = [:]
    private var writing = false
    private var removalSubmitted = false
    var awaitingRemoval: Bool { lock.withLock { removalSubmitted } }
    func markRemovalSubmitted() { lock.withLock { removalSubmitted = true } }

    // Multiple rounds can share a Store while an old PhotoKit callback is late.
    func acquireWrite() -> Bool {
        lock.withLock {
            guard !writing else { return false }
            writing = true
            return true
        }
    }

    func releaseWrite() {
        lock.withLock {
            writing = false
            removalSubmitted = false
        }
    }

    enum Access { case normal, readOnly, maintenance }

    init(at url: URL, access: Access = .normal, onClose: @escaping () -> Void = {}) throws {
        self.onClose = onClose
        let fd = access == .readOnly ? -1 : open(url.path + ".lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 || access == .readOnly else { throw StorageError("不能独占同步记录，请检查目录权限或退出其他实例") }
        var connection: OpaquePointer?
        let flags: Int32
        switch access {
        case .normal: flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        case .maintenance: flags = SQLITE_OPEN_READWRITE
        case .readOnly: flags = SQLITE_OPEN_READONLY
        }
        guard sqlite3_open_v2(url.path, &connection, flags, nil) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            if fd >= 0 { close(fd) }
            throw StorageError("打不开同步记录")
        }
        db = connection
        ownership = fd
        sqlite3_busy_timeout(db, 500)
        var version = 0
        try execute("PRAGMA user_version") { version = $0.int(0) }
        guard version == 1 || (version == 0 && access == .normal) else { throw StorageError("无法读取数据库版本 \(version)，已保留原文件") }
        guard access == .normal else { return }
        try execute("PRAGMA journal_mode=WAL")
        if version == 0 {
            let schema = Bundle(for: Store.self).url(forResource: "Schema", withExtension: "sql")
            guard let schema else { throw StorageError("缺少数据库定义") }
            try transaction {
                let sql = try String(contentsOf: schema, encoding: .utf8)
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
            }
        }
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close(db)
        if ownership >= 0 { close(ownership) }
        onClose()
    }

    enum Value {
        case text(String), integer(Int), blob(Data), null
    }
    struct Row {
        let handle: OpaquePointer
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(handle, i)) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(handle, i).map { String(cString: $0) } }
        func data(_ i: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(handle, i) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(handle, i)))
        }
    }

    private var error: StorageError { StorageError("SQLite · " + String(cString: sqlite3_errmsg(db))) }

    func execute(_ sql: String, _ values: [Value] = [], row: (Row) throws -> Void = { _ in }) throws {
        lock.lock()
        defer { lock.unlock() }
        var statement = statements[sql]
        if statement == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error }
            statements[sql] = statement
        }
        guard let stmt = statement else { throw error }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (n, value) in values.enumerated() {
            let i = Int32(n + 1)
            let rc: Int32
            switch value {
            case .text(let s): rc = sqlite3_bind_text(stmt, i, s, -1, copy)
            case .integer(let v): rc = sqlite3_bind_int64(stmt, i, Int64(v))
            case .blob(let b): rc = b.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), copy) }
            case .null: rc = sqlite3_bind_null(stmt, i)
            }
            guard rc == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(Row(handle: stmt))
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    func transaction(_ work: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func setSources(_ sources: [SourceFolder]) throws {
        for (n, item) in sources.enumerated() where sources.prefix(n).contains(where: item.overlaps) {
            throw SyncProblem("来源重复，或与已有目录重叠")
        }
        try transaction {
            try execute("UPDATE sources SET removed=1,enabled=0")
            for folder in sources {
                try execute("INSERT OR REPLACE INTO sources VALUES(?,?,?,0)",
                            [.text(folder.id), .text(folder.root.path), .integer(folder.enabled ? 1 : 0)])
            }
            if sources.contains(where: \.enabled) { try set("activated", "1") }
        }
    }

    func sources() throws -> [SourceFolder] {
        var all: [SourceFolder] = []
        try execute("SELECT path,enabled FROM sources WHERE removed=0 ORDER BY rowid") { row in
            all.append(SourceFolder(URL(fileURLWithPath: row.text(0)!, isDirectory: true), enabled: row.int(1) == 1))
        }
        return all
    }

    func setting(_ key: String) throws -> String? {
        var value: String?
        try execute("SELECT value FROM settings WHERE key=?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    func set(_ key: String, _ value: String) throws {
        try execute("INSERT OR REPLACE INTO settings VALUES(?,?)", [.text(key), .text(value)])
    }

    // An overlap is a continuity check, not a public Photos library UUID.
    // Never accept a completely different catalog as evidence of mass deletion.
    func checkContinuity(_ catalog: [Asset], areSharedAlbumCopies: (Set<String>) throws -> Bool) throws {
        let key = "catalogIDs"
        let previous = Set(try setting(key)?.components(separatedBy: "\n") ?? [])
        let ids = Set(catalog.map(\.id))
        if previous.count >= 2, ids.isDisjoint(with: previous), try !areSharedAlbumCopies(previous) {
            throw SyncProblem("未找到上次图库中的项目，请确认系统照片图库是否已切换")
        }
        let sample = catalog.prefix(16).map(\.id)
        if !sample.isEmpty, Set(sample) != previous { try set(key, sample.joined(separator: "\n")) }
    }

    func success(_ file: SourceFile) throws -> String? { try receipt(file)?.id }

    func receipt(_ file: SourceFile) throws -> (id: String, stamp: String)? {
        var receipt: (String, String)?
        try execute("SELECT successID,successStamp FROM files WHERE sourceID=? AND relativePath=?",
                    [.text(file.sourceID), .text(file.relativePath)]) {
            if let id = $0.text(0), let stamp = $0.text(1) { receipt = (id, stamp) }
        }
        return receipt
    }

    func record(_ file: SourceFile, skipped: String) throws {
        try execute("""
            INSERT INTO files(sourceID,relativePath,stamp,skipReason) VALUES(?,?,?,?)
            ON CONFLICT DO UPDATE SET stamp=excluded.stamp,skipReason=excluded.skipReason
            WHERE stamp!=excluded.stamp OR skipReason IS NOT excluded.skipReason
            """, [.text(file.sourceID), .text(file.relativePath), .text(file.stamp), .text(skipped)])
    }

    // Import history survives reindexing. The v1 database also stores verified
    // content and direct replacement relationships in the analysis table.
    func forEachImport(_ body: (String, String, String) throws -> Void) throws {
        try execute("SELECT sourceID,relativePath,successStamp,successID FROM files WHERE successID IS NOT NULL") { row in
            let path = URL(fileURLWithPath: row.text(0)!, isDirectory: true).appendingPathComponent(row.text(1)!).path
            try body(path, row.text(2)!, row.text(3)!)
        }
    }

    func confirmContent(_ path: String, version: String) throws {
        try execute("""
            UPDATE analysis SET rule='confirmed-sha256-v1' WHERE key=? AND revision=?
            AND representation='original' AND kind='content' AND rule='sha256-v1'
            """, [.text(path), .text(version)])
    }

    func saveUpgrade(_ upgrade: PhotoUpgrade, target: String) throws {
        let key = Value.text("asset:" + target)
        if upgrade.old.isEmpty {
            try execute("DELETE FROM analysis WHERE key=? AND kind='upgrade'", [key])
        } else {
            try execute("""
                INSERT OR REPLACE INTO analysis VALUES(?,'original','upgrade',NULL,'upgrade-v1',?,NULL,NULL,NULL)
                """, [key, .blob(try JSONEncoder().encode(upgrade))])
        }
    }

    func upgrades() throws -> [String: PhotoUpgrade] {
        var result = [String: PhotoUpgrade]()
        try execute("SELECT key,payload FROM analysis WHERE kind='upgrade' AND rule='upgrade-v1'") { row in
            guard let key = row.text(0), key.hasPrefix("asset:"), let data = row.data(1) else {
                throw StorageError("替代照片记录不完整")
            }
            result[String(key.dropFirst(6))] = try JSONDecoder().decode(PhotoUpgrade.self, from: data)
        }
        return result
    }

    func pair(_ id: String) throws -> PairRecord? {
        var result: PairRecord?
        try execute("SELECT record FROM pairs WHERE identity=?", [.text(id)]) {
            result = try JSONDecoder().decode(PairRecord.self, from: $0.data(0) ?? Data())
        }
        return result
    }

    func save(_ pair: PairRecord) throws {
        try execute("INSERT OR REPLACE INTO pairs VALUES(?,?)", [.text(pair.identity), .blob(try JSONEncoder().encode(pair))])
    }
}
