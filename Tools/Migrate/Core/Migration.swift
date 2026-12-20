import Foundation

struct MigrationReport: Codable {
    let input: [ContentID]
    let candidate: [ContentID]
    let conversion: ConversionReport
    let inspection: Inspection?
    var ready: Bool { conversion.unresolved == 0 && inspection?.approved == true }
}

enum Migration {
    private static func reportURL(_ output: URL) -> URL { output.appendingPathExtension("json") }

    static func preview(source: URL, output: URL, library: PhotoLibrary? = nil,
                        encoder: VisualEncoder? = nil, catalog: [Asset] = []) async throws -> MigrationReport {
        let lock = try MigrationLock(source)
        defer { withExtendedLifetime(lock) {} }
        try DatabaseFile.requireUnused(output)
        try DatabaseFile.requireUnused(reportURL(output))
        let legacy = try DatabaseFile(source)
        try legacy.validate(version: 1)
        let before = try DatabaseFile.identity(source)
        let assets = try await library?.catalog() ?? catalog
        var conversion = try await convert(legacy, output: output, catalog: assets, library: library)
        var inspection: Inspection?
        if let library, let encoder {
            inspection = try await Inspection.run(candidate: output, library: library, assets: assets,
                                                   encoder: encoder, conversion: conversion) { scan, scratch in
                try reconcile(&conversion, inspection: scan, scratch: scratch, output: output)
            }
            if let inspection, inspection.approved, !conversion.needsContent.isEmpty {
                try resolveMissingSkips(&conversion, inspected: inspection, source: legacy, output: output)
            }
        }
        let candidate = try DatabaseFile(output)
        try candidate.validate(version: 2)
        guard try candidate.scalar("SELECT count(*) FROM links") == String(conversion.relationships),
              try candidate.scalar("SELECT count(DISTINCT target) FROM links") == String(conversion.objects),
              try candidate.scalar("SELECT count(*) FROM links WHERE basis='imported'") == String(conversion.receipts),
              Set(conversion.entries.flatMap(\.rowids)).count == conversion.records else {
            throw StorageError("新旧库对账失败")
        }
        guard try DatabaseFile.identity(source) == before else { throw StorageError("预演期间旧库已变化") }
        let report = MigrationReport(input: before, candidate: try DatabaseFile.identity(output),
                                     conversion: conversion, inspection: inspection)
        let data = try JSONEncoder().encode(report)
        try data.write(to: reportURL(output), options: .withoutOverwriting)
        return report
    }

    // Only matched historical skips cross this boundary. Import receipts,
    // simulated creations, pending operations and cleanup plans stay in the copy.
    private static func reconcile(_ conversion: inout ConversionReport, inspection: Inspection,
                                  scratch: Store, output: URL) throws {
        guard !inspection.recovered.isEmpty else { return }
        let matches = Dictionary(uniqueKeysWithValues: inspection.recovered.map {
            (Conversion.Version(path: $0.path, stamp: $0.stamp), $0)
        })
        let candidate = try Store(at: output)
        try candidate.transaction {
            var saved = Set<String>()
            for (offset, entry) in conversion.entries.enumerated() {
                let key = Conversion.Version(path: entry.path, stamp: entry.stamp)
                guard let link = matches[key], let asset = inspection.catalog[link.target] else { continue }
                try candidate.saveLink(link)
                if saved.insert(asset.id).inserted {
                    try candidate.saveLinkedAsset(asset)
                    if let evidence = try scratch.representative(asset.id) {
                        try candidate.execute("INSERT OR REPLACE INTO portraits(target,evidence) VALUES(?,?)",
                                              [.text(asset.id), .blob(try PropertyListEncoder().encode(evidence))])
                    }
                }
                conversion.entries[offset] = .init(path: entry.path, stamp: entry.stamp, rowids: entry.rowids,
                                                    target: link.target, basis: link.basis, outcome: .linked,
                                                    reason: "预演扫描核实已有图库项目", candidates: entry.candidates,
                                                    verifySkip: true)
                if entry.outcome == .discarded { conversion.discarded -= 1 }
                else { conversion.unresolved -= 1 }
            }
            conversion.relationships += matches.count
            conversion.objects = Set(conversion.entries.compactMap(\.target)).count
            conversion.needsContent.removeAll { matches[$0] != nil }
        }
    }

    // A missing path is not evidence until its enabled root has been
    // enumerated completely. Never discard receipts or conflate an outage.
    private static func resolveMissingSkips(_ report: inout ConversionReport, inspected: Inspection,
                                            source: DatabaseFile, output: URL) throws {
        let active = try Store(at: output, access: .readOnly).sources().filter(\.enabled)
        let requested = Set(report.needsContent)
        var discarded = Set<Conversion.Version>()
        for (offset, item) in report.entries.enumerated() where item.outcome == .unresolved && item.target == nil {
            let version = Conversion.Version(path: item.path, stamp: item.stamp)
            guard requested.contains(version), inspected.sources[item.path] != item.stamp,
                  active.contains(where: { item.path.hasPrefix($0.id == "/" ? "/" : $0.id + "/") }),
                  !item.rowids.isEmpty else { continue }
            let ids = item.rowids.map(String.init).joined(separator: ",")
            let sql = "SELECT count(*) FROM files WHERE rowid IN (\(ids)) AND successID IS NULL AND skipReason='同名视频且无明确冲突'"
            guard try source.scalar(sql) == String(item.rowids.count) else { continue }
            report.entries[offset] = .init(path: item.path, stamp: item.stamp, rowids: item.rowids, target: nil,
                                           basis: nil, outcome: .discarded, reason: "已完整检查来源，旧同名版本已不在原路径，无法还原目标",
                                           candidates: item.candidates)
            discarded.insert(version)
        }
        report.needsContent.removeAll { discarded.contains($0) }
        report.discarded += discarded.count
        report.unresolved -= discarded.count
    }

    private static func convert(_ legacy: DatabaseFile, output: URL, catalog: [Asset],
                                library: PhotoLibrary?) async throws -> ConversionReport {
        // The default path is strictly database-only. A v1 filename, even an
        // absolute one, is never an instruction to read a real file.
        guard let library else {
            let store = try Store(at: output)
            let result = try Conversion.run(source: legacy.connection, into: store, catalog: catalog)
            if !catalog.isEmpty {
                try store.checkContinuity(catalog, areSharedAlbumCopies: { _ in false })
            }
            return result
        }
        let scratch = try workspace()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let draft = try Store(at: scratch.appendingPathComponent("draft.sqlite"))
        let first = try Conversion.run(source: legacy.connection, into: draft, catalog: catalog)
        var hashes = [ConversionReport.Version: ContentID]()
        let roots = try draft.sources().filter(\.enabled)
        for version in first.needsContent {
            let url = URL(fileURLWithPath: version.path, isDirectory: false)
            guard let root = roots.first(where: { url.pathComponents.starts(with: $0.root.pathComponents) }),
                  let kind = MediaKind.of(url) else { continue }
            try root.check()
            do {
                let file = try SourceFile(folder: root, url: url, kind: kind)
                guard file.fileKey == version.path, file.stamp == version.stamp else { continue }
                try file.validate()
                let hash = try Resource(file.url).contentID()
                try file.validate()
                hashes[version] = hash
            } catch where SourceFolder.isMissing(error) {
                try root.checkReadable()
            }
        }
        var originals = [String: [Part: ContentID]]()
        for asset in catalog {
            guard let parts = first.needsOriginal[asset.id], asset.revision != nil else { continue }
            for part in parts {
                guard case .unchanged = try await library.state(of: asset) else { throw StaleAsset() }
                let id = try await library.contentID(asset, part: part)
                guard case .unchanged = try await library.state(of: asset) else { throw StaleAsset() }
                originals[asset.id, default: [:]][part] = id
            }
        }
        return try Conversion.run(source: legacy.connection, into: Store(at: output), catalog: catalog,
                                  content: hashes, originals: originals)
    }

    static func apply(source: URL, output: URL, library: PhotoLibrary, encoder: VisualEncoder) async throws {
        let sourceLock = try MigrationLock(source)
        let candidateLock = try MigrationLock(output)
        defer { withExtendedLifetime((sourceLock, candidateLock)) {} }
        let report = try JSONDecoder().decode(MigrationReport.self, from: Data(contentsOf: reportURL(output)))
        guard report.ready, let prior = report.inspection else { throw StorageError("需要已通过的完整预演") }
        let legacy = try DatabaseFile(source)
        try legacy.validate(version: 1)
        let candidate = try DatabaseFile(output)
        try candidate.validate(version: 2)
        func unchanged() throws {
            guard try DatabaseFile.identity(source) == report.input,
                  try DatabaseFile.identity(output) == report.candidate else { throw StorageError("预演后数据库已变化") }
        }
        try unchanged()
        let fresh = try await Inspection.run(candidate: output, library: library, assets: library.catalog(),
                                             encoder: encoder, conversion: report.conversion)
        guard fresh.approved, fresh == prior else { throw StorageError("图库、来源或预计新增已变化，需要重新预演") }
        let backup = output.appendingPathExtension("before.sqlite")
        try legacy.snapshot(to: backup)
        try DatabaseFile(backup).validate(version: 1)
        try unchanged()
        // The database replacement is a single SQLite transaction. Keep the
        // original backup regardless of the outcome, never rename WAL files.
        let destination = try DatabaseFile(source, writable: true)
        try destination.replace(with: candidate)
        try destination.validate(version: 2)
    }

    static func workspace() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }
}
