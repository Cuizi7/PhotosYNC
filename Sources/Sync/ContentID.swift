import CryptoKit
import Foundation

// Raw file bytes, independent of SSCD's normalized input and the filename.
struct ContentID: Hashable, Sendable, Codable {
    let byteCount: Int
    let digest: Data
}

struct ContentHasher {
    private var sha = SHA256()
    private var bytes = 0

    mutating func update(_ data: Data) {
        sha.update(data: data)
        bytes += data.count
    }

    mutating func finish() throws -> ContentID {
        guard bytes > 0 else { throw MediaError.invalid }
        return ContentID(byteCount: bytes, digest: Data(sha.finalize()))
    }
}

extension Resource {
    func contentID(progress: () -> Void = {}) throws -> ContentID {
        defer { withExtendedLifetime(self) {} }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var stat = stat()
        guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG else { throw MediaError.invalid }
        var hash = ContentHasher()
        while true {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hash.update(data)
            progress()
        }
        let id = try hash.finish()
        guard id.byteCount == stat.st_size else { throw SyncProblem("计算内容指纹时原件长度发生变化") }
        return id
    }
}

extension PhotoLibrary {
    func contentID(_ asset: Asset, part: Part) async throws -> ContentID {
        try await resource(asset, part: part).contentID()
    }
}

// The directory workers consult this before decoding. Only the round publishes
// library entries and confirmed writes. A source analysis alone never counts.
final class PhotoContentIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var ids = Set<ContentID>()

    private var liveStills = [ContentID: Asset]()

    func insert(_ id: ContentID, asset: Asset?, part: Part) {
        lock.withLock {
            ids.insert(id)
            if let asset, asset.live, part == .original, asset.revision != nil {
                liveStills[id] = asset
            }
        }
    }

    func liveStill(_ id: ContentID) -> Asset? { lock.withLock { liveStills[id] } }
    func contains(_ id: ContentID) -> Bool { lock.withLock { ids.contains(id) } }
}
