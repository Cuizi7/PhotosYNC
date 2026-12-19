import Foundation

struct RepairSource {
    let source, relative, stamp, target: String
    let content: ContentID
    var path: String { source + "/" + relative }
}

struct RepairEntry {
    let keep, keepVersion, copyVersion: String
    let original: RepairSource
    let motion: RepairSource?
    let identity: String?

    // These are exact, independently pinned SQLite row versions. Neither value
    // may be used for PhotoKit lookups, eligibility or content verification.
    struct CacheVersions: Decodable {
        let original, motion: String
    }
    var historicalCache: CacheVersions?
    var originalCacheVersion: String { historicalCache?.original ?? copyVersion }
    var motionCacheVersion: String { historicalCache?.motion ?? copyVersion }

    var copy: String { original.target }
    var files: [RepairSource] { [original] + [motion].compactMap { $0 } }
    var input: EditedInput {
        if let motion, let identity {
            return .live(identity: identity, photo: original.content, motion: motion.content)
        }
        return .video(original.content)
    }
}

func requireRepair(_ ok: Bool, _ reason: String) throws {
    if !ok { throw StorageError(reason) }
}

// Shared only by the standalone tool and non-host XCTest. It cannot issue a Photos change.
struct RepairBatch {
    enum State { case ready, uncertain, acknowledged, completed }
    let entries: [RepairEntry]
    let digest: String

    init(entries: [RepairEntry], digest: String) throws {
        let ids = entries.flatMap { [$0.keep, $0.copy] }
        let files = entries.flatMap(\.files)
        let pairs = entries.compactMap(\.identity)
        try requireRepair(!entries.isEmpty && !digest.isEmpty && !ids.contains("") &&
                          Set(ids).count == ids.count && Set(files.map(\.path)).count == files.count &&
                          Set(pairs).count == pairs.count && !pairs.contains(""), "清单有缺项或重复")
        for item in entries {
            try requireRepair((item.motion == nil) == (item.identity == nil) &&
                              item.files.allSatisfy { $0.target == item.copy && !$0.stamp.isEmpty &&
                                $0.content.byteCount > 0 && $0.content.digest.count == 32 },
                              "实况配对或内容证据不完整")
        }
        self.entries = entries
        self.digest = digest
    }

    func verify(in library: PhotoLibrary, removed: Bool) async throws {
        let matcher = EditedOutputs(library: library, check: Task.checkCancellation)
        for entry in entries {
            guard let keeper = try await library.lookup(entry.keep), keeper.revision == entry.keepVersion,
                  !keeper.protected, keeper.edited else { throw StorageError("保留项已变化") }
            let copy = try await library.lookup(entry.copy)
            if removed {
                try requireRepair(copy == nil, "副本仍在图库，不能结算")
            } else {
                guard let copy, copy.revision == entry.copyVersion, copy.inUserLibrary,
                      !copy.protected, !copy.edited, !copy.extraMotion,
                      copy.kind == keeper.kind, copy.live == (entry.motion != nil),
                      copy.parts == (copy.live ? [.original, .motion] : [.original]),
                      try await library.canRetire(copy) else { throw StorageError("副本已变化或受保护") }
                try requireRepair(try await library.contentID(copy, part: .original) == entry.original.content,
                                  "副本原件与回执不符")
                if let movie = entry.motion {
                    try requireRepair(try await library.contentID(copy, part: .motion) == movie.content,
                                      "实况动态原件与回执不符")
                }
                try requireRepair(try await library.lookup(entry.copy) == copy, "核验期间副本发生变化")
            }
            guard try await matcher.match(entry.input, among: [keeper], read: library.contentID) != nil else {
                throw StorageError("保留项的当前编辑输出与已确认来源不符")
            }
        }
    }

    func state(in store: Store) throws -> State {
        if let (intent, placeholder) = try store.pending() {
            guard case let .editedCopyRepair(manifest, confirmed) = intent, manifest == digest,
                  placeholder == nil else { throw StorageError("有其他未决操作") }
            return confirmed ? .acknowledged : .uncertain
        }
        let first = entries[0].original
        var hasReceipt = false
        try store.execute("SELECT successID FROM files WHERE sourceID=? AND relativePath=?",
                          [.text(first.source), .text(first.relative)]) { hasReceipt = $0.text(0) != nil }
        try validate(in: store, corrected: !hasReceipt)
        return hasReceipt ? .ready : .completed
    }

    // Check the exact keys and values again inside the write transaction. In particular
    // two roots can give the same analysis key but distinct files-table keys.
    func validate(in store: Store, corrected: Bool) throws {
        let paths = Set(entries.flatMap { $0.files.map(\.path) })
        let copies = Set(entries.map(\.copy))
        var matchingRows = 0
        try store.execute("SELECT sourceID||'/'||relativePath,successID,successStamp FROM files") { row in
            let inScope = paths.contains(row.text(0) ?? "") || copies.contains(row.text(1) ?? "")
            if inScope && (!corrected || row.text(1) != nil || row.text(2) != nil) { matchingRows += 1 }
        }
        try requireRepair(matchingRows == (corrected ? 0 : paths.count), "同一来源路径或副本存在额外引用")
        for entry in entries {
            var cachedRoles = Set<String>()
            try store.execute("SELECT representation,kind,revision FROM analysis WHERE key=?",
                              [.text("asset:" + entry.copy)]) { row in
                let expectedVersion = row.text(0) == "motion" ? entry.motionCacheVersion : entry.originalCacheVersion
                try requireRepair(row.text(2) == expectedVersion, "副本缓存版本有变")
                cachedRoles.insert((row.text(0) ?? "") + "/" + (row.text(1) ?? ""))
            }
            let expected: Set<String> = entry.motion == nil ? ["original/content", "original/info"] :
                ["original/content", "original/info", "original/vector", "motion/content"]
            try requireRepair(cachedRoles == (corrected ? [] : expected), "副本缓存范围有变")
            for file in entry.files {
                var matched = false
                try store.execute("SELECT stamp,successID,successStamp,skipReason FROM files WHERE sourceID=? AND relativePath=?",
                                  [.text(file.source), .text(file.relative)]) { row in
                    matched = row.text(0) == file.stamp && row.text(1) == (corrected ? nil : entry.copy)
                        && row.text(2) == (corrected ? nil : file.stamp)
                        && row.text(3) == (corrected ? EditedInput.skipReason : nil)
                }
                let source = try store.cached(file.path, part: .original, version: file.stamp)
                let role: Part = file.path == entry.original.path ? .original : .motion
                let kind: MediaKind = role == .motion || entry.motion == nil ? .video : .photo
                try requireRepair(matched && source.content == file.content && source.confirmed == !corrected &&
                                  source.info?.kind == kind && source.info?.liveID == entry.identity, "来源版本或成功记录有变")
                if corrected {
                    let edit = try store.cached("asset:" + entry.keep, part: role == .original ? .edit : .editMotion,
                                                version: entry.keepVersion)
                    try requireRepair(edit.content == file.content && !edit.confirmed, "保留项编辑摘要不符")
                } else {
                    let version = role == .motion ? entry.motionCacheVersion : entry.originalCacheVersion
                    let copy = try store.cached("asset:" + entry.copy, part: role, version: version)
                    try requireRepair(copy.content == file.content, "副本分析证据有变")
                }
            }
            if let id = entry.identity {
                let record = try store.pair(id)
                if corrected {
                    try requireRepair(record == nil, "错误实况关系仍在")
                } else {
                    guard let record, record.target == entry.copy, record.identity == id, record.status == .complete,
                          record.members.isEmpty, record.covered.isEmpty, record.details?.isEmpty != false,
                          record.candidateIDs?.isEmpty != false, record.protectedIDs?.isEmpty != false,
                          record.revisions == [entry.copy: entry.motionCacheVersion],
                          record.upgrade == nil, record.replacedEdits == nil else { throw StorageError("实况关系有变") }
                }
            }
        }
    }

    func begin(in store: Store) throws {
        try store.transaction {
            try requireRepair(try state(in: store) == .ready, "已有提交或本批已修复")
            try store.begin(.editedCopyRepair(manifest: digest, confirmed: false))
        }
    }

    func reject(in store: Store) throws {
        try store.transaction {
            try requireRepair(try state(in: store) == .uncertain, "拒绝结果与未决操作不符")
            try validate(in: store, corrected: false)
            try store.execute("DELETE FROM pending WHERE slot=1")
        }
    }

    func acknowledge(in store: Store) throws {
        try store.transaction {
            try requireRepair(try state(in: store) == .uncertain, "系统回执与未决操作不符")
            let receipt = Intent.editedCopyRepair(manifest: digest, confirmed: true)
            try store.execute("UPDATE pending SET operation=? WHERE slot=1", [.blob(try JSONEncoder().encode(receipt))])
        }
    }

    func finish(in store: Store, library: PhotoLibrary, check: () throws -> Void = {}) async throws {
        try requireRepair(try state(in: store) == .acknowledged, "没有确定的系统成功回执")
        try await verify(in: library, removed: true)
        try check()
        try store.transaction {
            try requireRepair(try state(in: store) == .acknowledged, "未决操作有变")
            try validate(in: store, corrected: false)
            for entry in entries {
                for file in entry.files {
                    try store.execute("""
                        UPDATE files SET successID=NULL,successStamp=NULL,skipReason=?
                        WHERE sourceID=? AND relativePath=? AND stamp=? AND successID=? AND successStamp=?
                        """, [.text(EditedInput.skipReason), .text(file.source), .text(file.relative),
                              .text(file.stamp), .text(entry.copy), .text(file.stamp)])
                    try store.saveContent(file.content, key: file.path, part: .original, version: file.stamp)
                    let role: Part = file.path == entry.original.path ? .edit : .editMotion
                    try store.saveContent(file.content, key: "asset:" + entry.keep, part: role, version: entry.keepVersion)
                }
                if let id = entry.identity { try store.execute("DELETE FROM pairs WHERE identity=?", [.text(id)]) }
                let key = Store.Value.text("asset:" + entry.copy)
                try store.execute("""
                    DELETE FROM analysis WHERE key=? AND
                    ((representation='original' AND revision=? AND kind IN ('content','info','vector')) OR
                     (representation='motion' AND revision=? AND kind='content'))
                    """, [key, .text(entry.originalCacheVersion), .text(entry.motionCacheVersion)])
                try store.execute("SELECT 1 FROM analysis WHERE key=?", [key]) { _ in
                    throw StorageError("副本存在其他分析记录")
                }
            }
            try store.execute("DELETE FROM pending WHERE slot=1")
            try requireRepair(try state(in: store) == .completed, "结算结果不完整")
        }
    }
}
