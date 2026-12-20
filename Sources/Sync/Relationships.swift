import Foundation

enum FileRole: String, Codable { case still, motion, video, raw }
enum LinkBasis: String, Codable { case imported, original, edited, visual, sameVideo, live }

struct FileLink: Codable, Equatable {
    let path: String
    let stamp: String
    let target: String
    let role: FileRole
    let basis: LinkBasis
    let content: ContentID?
    let identity: String?
    let matchedID: String

    init(path: String, stamp: String, target: String, role: FileRole, basis: LinkBasis,
         content: ContentID?, identity: String? = nil, matchedID: String? = nil) {
        self.path = path
        self.stamp = stamp
        self.target = target
        self.role = role
        self.basis = basis
        self.content = content
        self.identity = identity
        self.matchedID = matchedID ?? target
    }
}

extension Store {
    func links() throws -> [FileLink] {
        var result = [FileLink]()
        try execute("SELECT path,stamp,target,role,basis,bytes,digest,identity,matchedID FROM links") { row in
            guard let role = FileRole(rawValue: row.text(3)!), let basis = LinkBasis(rawValue: row.text(4)!) else {
                throw StorageError("无法识别文件关系")
            }
            let content = row.data(6).map { ContentID(byteCount: row.int(5), digest: $0) }
            result.append(FileLink(path: row.text(0)!, stamp: row.text(1)!, target: row.text(2)!,
                                   role: role, basis: basis, content: content, identity: row.text(7), matchedID: row.text(8)!))
        }
        return result
    }

    func link(_ links: [FileLink], asset: Asset?) throws {
        try transaction {
            for link in links { try saveLink(link) }
            if let asset { try saveLinkedAsset(asset) }
        }
    }

    // Only explicit cleanup can redirect a confirmed import. Rechecking an
    // ordinary skip may select a new owner after an edit or resource change.
    func saveLink(_ link: FileLink) throws {
        try execute("""
            INSERT INTO links(path,stamp,target,matchedID,role,basis,identity,bytes,digest)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(path,stamp) DO UPDATE SET
              target=excluded.target,matchedID=excluded.matchedID,role=excluded.role,basis=excluded.basis,
              identity=excluded.identity,bytes=excluded.bytes,digest=excluded.digest
            WHERE links.basis!='imported'
            """, [.text(link.path), .text(link.stamp), .text(link.target), .text(link.matchedID),
                  .text(link.role.rawValue), .text(link.basis.rawValue), link.identity.map(Value.text) ?? .null,
                  link.content.map { .integer($0.byteCount) } ?? .null, link.content.map { .blob($0.digest) } ?? .null])
    }

    func saveLinkedAsset(_ asset: Asset) throws {
        try execute("INSERT OR REPLACE INTO linkedAssets VALUES(?,?)",
                    [.text(asset.id), .blob(try JSONEncoder().encode(asset))])
    }

    func linkedAssets() throws -> [String: Asset] {
        var result = [String: Asset]()
        try execute("""
            SELECT target,snapshot FROM linkedAssets AS a
            WHERE EXISTS (SELECT 1 FROM links WHERE target=a.target)
            """) { row in
            let asset = try JSONDecoder().decode(Asset.self, from: row.data(1) ?? Data())
            guard asset.id == row.text(0) else { throw StorageError("图库项目与关联记录不符") }
            result[asset.id] = asset
        }
        return result
    }

    func transferLinks(from old: String, to target: String) throws {
        try execute("UPDATE links SET target=? WHERE target=?", [.text(target), .text(old)])
        try execute("DELETE FROM linkedAssets WHERE target=?", [.text(old)])
        try execute("DELETE FROM portraits WHERE target=?", [.text(old)])
    }

    func success(_ file: SourceFile) throws -> String? { try receipt(file)?.id }

    func receipt(_ file: SourceFile) throws -> (id: String, stamp: String)? {
        var receipt: (String, String)?
        try execute("""
            SELECT matchedID,stamp FROM links WHERE path=? AND basis='imported'
            ORDER BY stamp=? DESC, rowid DESC LIMIT 1
            """, [.text(file.fileKey), .text(file.stamp)]) { receipt = ($0.text(0)!, $0.text(1)!) }
        return receipt
    }

    func confirmContent(_ path: String, version: String) throws {
        try execute("""
            UPDATE analysis SET rule='confirmed-sha256-v1' WHERE key=? AND revision=?
            AND representation='original' AND kind='content' AND rule='sha256-v1'
            """, [.text(path), .text(version)])
        try execute("""
            UPDATE links SET (bytes,digest) = (
              SELECT width,digest FROM analysis WHERE key=? AND revision=? AND representation='original'
                AND kind='content' AND rule='confirmed-sha256-v1' AND width>0 AND length(digest)=32
            ) WHERE path=? AND stamp=? AND basis='imported' AND digest IS NULL
            """, [.text(path), .text(version), .text(path), .text(version)])
    }
}
