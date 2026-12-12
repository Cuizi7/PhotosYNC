import Foundation

struct LibraryUnavailable: LocalizedError {
    let errorDescription: String?
}

enum Part: String, Codable { case original, edit, motion }

struct Asset: Identifiable, Hashable, Codable {
    let id: String
    var name: String
    let kind: MediaKind
    var revision: String?
    var live = false
    var edited = false
    var duration: Double = 0
    var protected = false
    var extraMotion = false
    var inUserLibrary = true
}

final class Resource {
    let url: URL
    let name: String
    private let release: () -> Void

    init(_ url: URL, named: String? = nil, release: @escaping () -> Void = {}) {
        self.url = url
        self.name = named ?? url.lastPathComponent
        self.release = release
    }

    deinit { release() }
}

struct PairRecord: Codable, Equatable {
    let identity: String
    var target: String
    var members: [String]
    var audio: Bool
    var status: Status
    var revisions: [String: String] = [:]
    var covered: [String: String] = [:]
    enum Status: String, Codable { case verify, complete, retained, deleted }
}

struct Import {
    var files: [SourceFile]
    var photo: Resource?
    var video: Resource?
    var previous = [Asset]()
    var identity: String?
    var audio = false
}

enum Change {
    case create(Import)
    case remove(old: [Asset], keeping: Asset, pair: PairRecord)
}

enum Outcome: Equatable {
    case saved(String?)
    case rejected(String)
    case unknown
}

protocol PhotoLibrary: AnyObject {
    func catalog() async throws -> [Asset]
    func lookup(_ id: String) async throws -> Asset?
    func resource(_ asset: Asset, part: Part) async throws -> Resource
    func playable(_ asset: Asset) async throws -> Bool
    func canRetire(_ asset: Asset) async throws -> Bool
    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void) async -> Outcome
}
