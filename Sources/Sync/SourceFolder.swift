import Foundation

struct DirectoryPage {
    var files = [SourceFile]()
    var folders = [URL]()
    var errors = [String: String]()
}

struct SyncProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func statOf(_ url: URL) throws -> stat {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

private extension URL {
    // Foundation may enumerate /var under /private/var. Never canonicalize
    // arbitrary user links, even if the destination appears to be in scope.
    var sourceURL: URL {
        let path = self.path
        let data = "/System/Volumes/Data"
        if path.hasPrefix(data + "/") {
            let local = String(path.dropFirst(data.count))
            if let component = local.split(separator: "/").first {
                let base = "/" + component
                var a = stat(), b = stat()
                if lstat(String(base), &a) == 0, lstat(data + base, &b) == 0,
                   a.st_mode & S_IFMT == S_IFDIR, a.st_dev == b.st_dev, a.st_ino == b.st_ino {
                    return URL(fileURLWithPath: local, isDirectory: hasDirectoryPath)
                }
            }
        }
        for alias in ["/var", "/tmp"] where path == alias || path.hasPrefix(alias + "/") {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: alias)) == "private" + alias {
                return URL(fileURLWithPath: "/private" + path, isDirectory: hasDirectoryPath)
            }
        }
        return self
    }

    func requireDirectory() throws {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for part in pathComponents.dropFirst() {
            current.appendPathComponent(part, isDirectory: true)
            guard part != "..", try statOf(current).st_mode & S_IFMT == S_IFDIR else {
                throw SyncProblem("路径必须是实际目录，不能包含符号链接")
            }
        }
    }
}

struct SourceFolder: Codable, Hashable, Identifiable, Sendable {
    let root: URL
    var enabled: Bool
    var id: String { root.path }

    init(_ url: URL, enabled: Bool = true) {
        root = url.sourceURL
        self.enabled = enabled
    }

    func overlaps(_ other: SourceFolder) -> Bool {
        let a = root.pathComponents, b = other.root.pathComponents
        return a.starts(with: b) || b.starts(with: a)
    }

    func check() throws { try root.requireDirectory() }

    func list(_ folder: URL) async throws -> DirectoryPage {
        let location = folder.sourceURL
        guard location.pathComponents.starts(with: root.pathComponents) else { throw SyncProblem("目录超出来源范围") }
        try location.requireDirectory()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isRegularFileKey]
        let entries = try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: Array(keys),
                                                                  options: [.skipsHiddenFiles])
        var page = DirectoryPage()
        for entry in entries {
            try Task.checkCancellation()
            do {
                let values = try entry.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, values.isPackage != true else { continue }
                if values.isDirectory == true {
                    page.folders.append(entry)
                } else if values.isRegularFile == true, let kind = MediaKind.of(entry) {
                    page.files.append(try SourceFile(folder: self, url: entry, kind: kind))
                }
            } catch { page.errors[entry.path] = error.localizedDescription }
        }
        return page
    }
}

struct SourceFile: Hashable, Codable, Sendable {
    let url: URL
    let sourceID: String
    let relativePath: String
    let kind: MediaKind
    let stamp: String

    var name: String { url.lastPathComponent }
    var fileKey: String { url.path }

    init(folder: SourceFolder, url: URL, kind: MediaKind) throws {
        let original = url.sourceURL
        let root = folder.root.pathComponents
        guard original.pathComponents.starts(with: root) else { throw SyncProblem("文件超出来源范围") }
        self.url = original
        sourceID = folder.id
        relativePath = original.pathComponents.dropFirst(root.count).joined(separator: "/")
        self.kind = kind
        stamp = try Self.version(original)
    }

    private static func version(_ file: URL) throws -> String {
        let info = try statOf(file)
        guard info.st_mode & S_IFMT == S_IFREG else { throw SyncProblem("文件已不是普通文件") }
        return "\(info.st_size)/\(info.st_mtimespec.tv_sec)/\(info.st_mtimespec.tv_nsec)"
    }

    func validate() throws {
        try url.deletingLastPathComponent().requireDirectory()
        guard try Self.version(url) == stamp else { throw SyncProblem("读取期间文件已变化") }
    }
}

extension MediaKind {
    static func of(_ url: URL) -> Self? {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "jpe", "png", "tiff", "tif", "heic", "heif", "gif", "webp", "bmp", "avif", "jp2", "jxl":
            return .photo
        case "mov", "mp4", "m4v", "avi", "mpg", "mpeg", "mts", "m2ts", "3gp", "3g2", "dv", "webm", "mkv", "wmv":
            return .video
        default:
            return nil
        }
    }
}
