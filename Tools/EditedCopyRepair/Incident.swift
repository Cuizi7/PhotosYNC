import Foundation
import CryptoKit

// The hashes bind this executable to the reviewed local incident, not to a
// moving Photos duplicate album or an arbitrary list of identifiers.
struct Incident {
    private struct Group: Decodable {
        let grp, kind, sizeB, movBytes: Int
        let keep, victim, versionA, versionB, sha, movSHA: String
    }

    private struct Link: Decodable {
        let grp, bytes, enabled, removed: Int
        let keep, victim, sourceID, relativePath, stamp, successStamp, media, role, sha, rule: String
        let skipReason, pairing: String?
    }

    let directory: URL
    let batch: RepairBatch
    let photos = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
    let records = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PhotosYNC-v2/records.sqlite")

    private static let pinned = [
        "cache-versions.json": "fa9500a32743105b4bf2ed96802e83d2b8782dddf67a6e572a13d5838107f5c5",
        "system.json": "d9b846b4b118e2518e83993192c826bd57851e4c2854b9964427f8a31d811741",
        "links.json": "ec0acae5771b386d910f845ea26d08e8b07cee709c39fcda6db27c469ebd0ca2",
        "impact.json": "7e5bf8a2274f725a9de408cb6ac470a087d8e229a8450a60562c34cadebf45d2",
        "guard.sql": "c2f574d339f1ed6581db9b1b2f69617024a6d32f126fdf6500f8d9e9d1b8aa83",
        "links.sql": "668536b6d897d982a7938bca2bfa2ee7b33a9a4cdb81c69b69e8c55a94b3b896",
        "impact.sql": "663a21516ebe23c94fd3f27ede733fdcca2510f66cb85948e3e2af15122f0067"
    ]
    private let files: [String: Data]

    init(directory: URL) throws {
        self.directory = directory
        var files = [String: Data]()
        var sha = SHA256()
        for name in Self.pinned.keys.sorted() {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            let digest = SHA256.hash(data: data)
            try requireRepair(digest.map { String(format: "%02x", $0) }.joined() == Self.pinned[name],
                              "\(name) 与已核准的快照不符")
            files[name] = data
            sha.update(data: Data(digest))
        }
        self.files = files
        let groups = try JSONDecoder().decode([Group].self, from: files["system.json"]!)
        let links = try JSONDecoder().decode([Link].self, from: files["links.json"]!)
        try requireRepair(groups.count == 129 && Set(groups.map(\.grp)).count == 129 &&
                          groups.filter { $0.kind == 3 }.count == 128 && groups.filter { $0.kind == 4 }.count == 1 &&
                          links.count == 257 && links.reduce(0) { $0 + $1.bytes } == 637_583_212, "清单范围不符")
        let historical = try JSONDecoder().decode([String: RepairEntry.CacheVersions].self,
                                                   from: files["cache-versions.json"]!)
        let liveCopies = Set(groups.filter { $0.kind == 3 }.map(\.victim))
        try requireRepair(historical.count == 5 && Set(historical.keys).isSubset(of: liveCopies),
                          "旧缓存清单与固定范围不符")
        let byGroup = Dictionary(grouping: links, by: \.grp)
        let entries = try groups.map { group -> RepairEntry in
            let rows = byGroup[group.grp] ?? []
            let live = group.kind == 3
            try requireRepair(rows.count == (live ? 2 : 1), "来源数量不符")
            func source(_ role: String, _ size: Int, _ hash: String) throws -> RepairSource {
                guard let row = rows.first(where: { $0.role == role }), row.bytes == size, row.sha == hash,
                      row.keep == group.keep, row.victim == group.victim, row.stamp == row.successStamp,
                      row.skipReason == nil, row.rule == "confirmed-sha256-v1", row.enabled == 0, row.removed == 1,
                      row.media == (live && role == "original" ? "photo" : "video"),
                      (row.pairing != nil) == live, row.pairing == rows.first?.pairing else {
                    throw StorageError("组 \(group.grp) 的资源角色或导入记录不符")
                }
                let hex = Array(hash)
                let bytes = stride(from: 0, to: hex.count, by: 2).compactMap {
                    UInt8(String(hex[$0...min($0 + 1, hex.count - 1)]), radix: 16)
                }
                return RepairSource(source: row.sourceID, relative: row.relativePath, stamp: row.stamp,
                                    target: row.victim, content: ContentID(byteCount: size, digest: Data(bytes)))
            }
            guard let keepDate = Double(group.versionA), let copyDate = Double(group.versionB) else {
                throw StorageError("缺少版本")
            }
            let cache = historical[group.victim]
            if let cache {
                guard let still = UInt64(cache.original, radix: 16), let movie = UInt64(cache.motion, radix: 16),
                      Double(bitPattern: still) <= copyDate, Double(bitPattern: movie) < copyDate else {
                    throw StorageError("旧缓存版本必须早于已核对的照片版本")
                }
            }
            return try RepairEntry(keep: group.keep, keepVersion: String(keepDate.bitPattern, radix: 16),
                                   copyVersion: String(copyDate.bitPattern, radix: 16),
                                   original: source("original", group.sizeB, group.sha),
                                   motion: live ? source("motion", group.movBytes, group.movSHA) : nil,
                                   identity: rows.first?.pairing, historicalCache: cache)
        }
        batch = try RepairBatch(entries: entries, digest: Data(sha.finalize()).base64EncodedString())
    }

    private func query(_ database: URL, _ statement: String) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-init", "/dev/null", "-bail", "-readonly", "-json", "-cmd", ".timeout 4000",
                             database.path, statement]
        process.standardOutput = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try requireRepair(process.terminationStatus == 0, "本机只读核对失败")
        return result
    }

    func audit(beforeRemoval: Bool, pending: Bool) throws {
        // The SQL uses readfile('system.json') and includes read-only checks of
        // keywords, albums, import provenance and cross-references.
        try requireRepair(try Data(contentsOf: directory.appendingPathComponent("system.json")) == files["system.json"],
                          "清单已变化")
        if beforeRemoval {
            let groups = try query(photos, String(decoding: files["guard.sql"]!, as: UTF8.self))
            try requireRepair(groups == files["system.json"], "重复组、资源、版本或保护状态已变化")
        } else {
            try checkRemoved()
        }
        let links = try query(records, String(decoding: files["links.sql"]!, as: UTF8.self))
        try requireRepair(links == files["links.json"], "来源、配对或资源回执变化")
        let summary = try query(records, String(decoding: files["impact.sql"]!, as: UTF8.self))
        var expected = String(decoding: files["impact.json"]!, as: UTF8.self)
        if pending { expected = expected.replacingOccurrences(of: "\"pendingWrites\":0", with: "\"pendingWrites\":1") }
        try requireRepair(summary == Data(expected.utf8), "引用、路径归属或未决操作变化")
    }

    func checkRemoved() throws {
        let result = try query(photos, """
            WITH ids AS (SELECT substr(json_extract(value,'$.keep'),1,36) k,
                                substr(json_extract(value,'$.victim'),1,36) v,
                                json_extract(value,'$.versionA') revision
                         FROM json_each(CAST(readfile('system.json') AS TEXT)))
            SELECT count(*) AS valid FROM ids
            JOIN ZASSET a ON a.ZUUID=ids.k LEFT JOIN ZASSET b ON b.ZUUID=ids.v
            WHERE a.ZTRASHEDSTATE=0 AND a.ZADJUSTMENTSSTATE>0 AND a.ZHIDDEN=0
              AND printf('%!.17g',a.ZMODIFICATIONDATE)=ids.revision
              AND (b.Z_PK IS NULL OR b.ZTRASHEDSTATE>0);
            """)
        let counts = try JSONDecoder().decode([[String: Int]].self, from: result)
        try requireRepair(counts == [["valid": 129]], "图库尚未确认全部保留项和副本状态")
    }
}
