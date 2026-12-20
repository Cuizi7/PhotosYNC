import Foundation
import SQLite3

struct ConversionReport: Codable {
    struct Version: Codable, Hashable {
        let path, stamp: String
    }

    struct Entry: Codable {
        enum Outcome: String, Codable { case linked, discarded, unresolved }
        let path, stamp: String
        let rowids: [Int]
        let target: String?
        let basis: LinkBasis?
        let outcome: Outcome
        let reason: String
        let candidates: [String]
        var verifySkip = false
    }

    var records = 0
    var receipts = 0
    var relationships = 0
    var objects = 0
    var unresolved = 0
    var discarded = 0
    var versions = 0
    var needsContent = [Version]()
    var needsOriginal = [String: Set<Part>]()
    var entries = [Entry]()
}

enum Conversion {
    typealias Version = ConversionReport.Version

    static func run(source: OpaquePointer, into store: Store, catalog: [Asset] = [],
                    content: [Version: ContentID] = [:],
                    originals: [String: [Part: ContentID]] = [:]) throws -> ConversionReport {
        var report = ConversionReport()
        try store.transaction {
            let rows = LegacyRows(source: source)
            let removedPairs = try rows.copy(to: store)
            let files = try rows.files(report: &report)
            let index = try ConversionIndex(store: store, catalog: catalog, files: files, content: content,
                                            originals: originals, removedPairs: removedPairs)
            try index.restore(files, report: &report)
        }
        return report
    }
}

struct LegacyFile {
    let version: Conversion.Version
    var rows = Set<Int>()
    var receipts = Set<String>()
    var reasons = Set<String>()
    var kind: MediaKind? {
        MediaKind.of(URL(fileURLWithPath: version.path, isDirectory: false))
    }
    var size: Int { Int(version.stamp.prefix { $0 != "/" }) ?? 0 }
}

private struct LegacyRows {
    let source: OpaquePointer

    private func read(_ sql: String, _ body: (Store.Row) throws -> Void) throws {
        var statement: OpaquePointer?
        func failure() -> StorageError { StorageError(String(cString: sqlite3_errmsg(source))) }
        guard sqlite3_prepare_v2(source, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try body(Store.Row(handle: statement))
            case SQLITE_DONE: return
            default: throw failure()
            }
        }
    }

    func copy(to store: Store) throws -> Set<String> {
        var removedPairs = Set<String>()
        for (table, columns) in [("sources", "id,path,enabled,removed"), ("settings", "key,value"),
                                 ("analysis", "key,representation,kind,revision,rule,payload,width,height,digest")] {
            let count = columns.split(separator: ",").count
            let parameters = Array(repeating: "?", count: count).joined(separator: ",")
            let insert = "INSERT INTO \(table)(\(columns)) VALUES(\(parameters))"
            try read("SELECT \(columns) FROM \(table) ORDER BY rowid") { row in
                let values: [Store.Value] = try (0..<Int32(count)).map { column in
                    switch sqlite3_column_type(row.handle, column) {
                    case SQLITE_TEXT: return .text(row.text(column)!)
                    case SQLITE_INTEGER: return .integer(row.int(column))
                    case SQLITE_BLOB: return .blob(row.data(column) ?? Data())
                    case SQLITE_NULL: return .null
                    default: throw StorageError("旧记录包含不支持的字段类型")
                    }
                }
                try store.execute(insert, values)
            }
        }
        try read("SELECT identity,record FROM pairs") { row in
            var data = row.data(1) ?? Data()
            if var record = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               record["status"] as? String == "deleted", let identity = row.text(0) {
                removedPairs.insert(identity)
                // v1 only changed status on disappearance. A settled removal
                // remains settled. All review state expires after indexing.
                record["status"] = "complete"
                data = try JSONSerialization.data(withJSONObject: record)
            }
            let pair = try JSONDecoder().decode(PairRecord.self, from: data)
            guard pair.identity == row.text(0), !pair.identity.isEmpty, !pair.target.isEmpty else {
                throw StorageError("旧配对记录身份不完整")
            }
            try store.save(pair)
        }
        return removedPairs
    }

    func files(report: inout ConversionReport) throws -> [LegacyFile] {
        var grouped = [Conversion.Version: LegacyFile]()
        try read("SELECT rowid,sourceID,relativePath,stamp,skipReason,successID,successStamp FROM files ORDER BY rowid") { row in
            let root = row.text(1)!, relative = row.text(2)!
            guard root.hasPrefix("/"), !relative.isEmpty, !relative.hasPrefix("/"),
                  !relative.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw StorageError("旧来源路径无效")
            }
            let path = (root == "/" ? "" : root) + "/" + relative
            let current = Conversion.Version(path: path, stamp: row.text(3)!)
            grouped[current, default: LegacyFile(version: current)].rows.insert(row.int(0))
            if let reason = row.text(4) { grouped[current]?.reasons.insert(reason) }
            if let id = row.text(5), let stamp = row.text(6), !id.isEmpty, !stamp.isEmpty {
                let success = Conversion.Version(path: path, stamp: stamp)
                grouped[success, default: LegacyFile(version: success)].rows.insert(row.int(0))
                grouped[success]?.receipts.insert(id)
            } else if row.text(5) != nil || row.text(6) != nil {
                throw StorageError("旧导入回执不完整")
            }
            report.records += 1
        }
        report.versions = grouped.count
        return grouped.values.sorted { ($0.version.path, $0.version.stamp) < ($1.version.path, $1.version.stamp) }
    }
}
