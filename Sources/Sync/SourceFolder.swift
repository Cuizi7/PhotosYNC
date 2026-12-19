import Foundation

struct DirectoryPage {
    var files = [SourceFile]()
    var folders = [URL]()
    var errors = [Issue]()
}

struct SyncProblem: LocalizedError {
    let errorDescription: String?
    let code: Issue.Code
    init(_ message: String, code: Issue.Code = .other) {
        errorDescription = message
        self.code = code
    }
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

enum RootAccess<Value> {
    case ready(Value)
    case offline
    case failed(Issue)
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

    static func isMissing(_ error: Error) -> Bool {
        switch error {
        case POSIXError.ENOENT, CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile: return true
        default: return false
        }
    }

    // Call only at the root boundary. A missing child does not prove the root is offline.
    func access<T>(_ operation: () async throws -> T) async throws -> RootAccess<T> {
        do { return .ready(try await operation()) }
        catch {
            try SyncInterrupted.propagate(error)
            if Self.isMissing(error) { return .offline }
            switch error {
            case POSIXError.ETIMEDOUT:
                return .failed(Issue(stage: .stalled, path: id, reason: error.localizedDescription,
                                     code: .sourceTimeout, sourceID: id))
            case let problem as SyncProblem where problem.code == .sourceTimeout || problem.code == .sourceBusy:
                return .failed(Issue(stage: .stalled, path: id, error: problem, sourceID: id))
            default:
                return .failed(Issue(stage: .access, path: id, reason: error.localizedDescription,
                                     code: .sourceAccess, sourceID: id))
            }
        }
    }

    func probe(using reads: SourceReads) async throws -> RootAccess<Void> {
        try await access { try await reads.perform(id) { try checkReadable() } }
    }

    func check() throws { try root.requireDirectory() }

    func checkReadable() throws {
        try check()
        guard let stream = opendir(root.path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(stream) }
        errno = 0
        if readdir(stream) == nil, errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func list(_ folder: URL, reads: SourceReads = SourceReads()) async throws -> DirectoryPage {
        try await describeEntries(entryURLs(in: folder, reads: reads), reads: reads)
    }

    func entryURLs(in folder: URL, reads: SourceReads) async throws -> [URL] {
        let location = folder.sourceURL
        guard location.pathComponents.starts(with: root.pathComponents) else { throw SyncProblem("目录超出来源范围") }
        // Enumerate names first. An SMB stat for one entry can itself stall.
        return try await reads.directory(id, at: location.path) { progress in
            try location.requireDirectory()
            guard let stream = opendir(location.path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { closedir(stream) }
            var entries = [URL]()
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    return entries
                }
                progress()
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    FileManager.default.string(withFileSystemRepresentation: $0.baseAddress!.assumingMemoryBound(to: CChar.self),
                                               length: Int(entry.pointee.d_namlen))
                }
                if !name.hasPrefix(".") { entries.append(location.appendingPathComponent(name, isDirectory: false)) }
            }
        }
    }

    func describeEntries(_ entries: [URL], reads: SourceReads) async throws -> DirectoryPage {
        var page = DirectoryPage()
        for entry in entries {
            do {
                let (folder, file) = try await reads.attributes(id, at: entry.path) { () -> (URL?, SourceFile?) in
                    let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
                                                                    .isRegularFileKey, .isHiddenKey])
                    guard values.isSymbolicLink != true, values.isPackage != true, values.isHidden != true else {
                        return (nil, nil)
                    }
                    if values.isDirectory == true { return (entry, nil) }
                    guard values.isRegularFile == true, let kind = MediaKind.of(entry) else { return (nil, nil) }
                    return (nil, try SourceFile(folder: self, url: entry, kind: kind))
                }
                if let folder { page.folders.append(folder) }
                if let file { page.files.append(file) }
            } catch is CancellationError { throw CancellationError() }
            catch { page.errors.append(Issue(stage: .read, path: entry.path, error: error, sourceID: id)) }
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
    var isMOV: Bool { kind == .video && url.pathExtension.lowercased() == "mov" }
    var byteCount: Int { Int(stamp.prefix { $0 != "/" }) ?? 0 }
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
        case "jpg", "jpeg", "jpe", "png", "heic", "heif", "gif", "webp", "bmp", "avif", "jp2", "jxl":
            return .photo
        case "mov", "mp4", "m4v", "avi", "mpg", "mpeg", "mts", "m2ts", "3gp", "3g2", "dv", "webm", "mkv", "wmv":
            return .video
        default:
            return nil
        }
    }
}
