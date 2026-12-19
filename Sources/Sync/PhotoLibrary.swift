import Foundation

struct LibraryUnavailable: LocalizedError {
    let errorDescription: String?
}

enum AssetState {
    case unchanged, changed(Asset), missing
}

// A pinned resource cannot be read using an earlier catalog version.
// Only background review may defer this result. Submission stays strict.
struct StaleAsset: LocalizedError {
    var errorDescription: String? { "图库项目已变化，等待重新核对" }
}

enum Part: String, Codable { case original, edit, motion, editMotion }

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
    var parts: Set<Part> = [.original]
    // Optional so older serialized snapshots remain decodable.
    var ambiguousEdit: Part?
    // A download may make a previously unknown size available without changing the asset.
    var resourceSizes: [Part: Int] = [:]

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.kind == rhs.kind && lhs.revision == rhs.revision &&
        lhs.live == rhs.live && lhs.edited == rhs.edited && lhs.duration == rhs.duration &&
        lhs.protected == rhs.protected && lhs.extraMotion == rhs.extraMotion && lhs.inUserLibrary == rhs.inUserLibrary && lhs.parts == rhs.parts &&
        lhs.ambiguousEdit == rhs.ambiguousEdit
    }
}

final class TemporarySpace: @unchecked Sendable {
    static let shared = TemporarySpace()
    private let lock = NSLock()
    let limit: Int
    private var bytes = 0
    init(limit: Int = Resource.temporaryLimit) { self.limit = limit }

    func reserve(_ count: Int, heldByRequest: Int = 0) throws {
        try lock.withLock {
            guard heldByRequest <= limit - count else { throw MediaError.originalTooLarge }
            guard bytes <= limit - count else { throw MediaError.spaceBusy }
            bytes += count
        }
    }

    func release(_ count: Int) { lock.withLock { bytes -= count } }
}

final class Resource {
    static let temporaryLimit = 2 << 30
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

struct PhotoDetail: Codable, Equatable {
    let width: Int
    let height: Int
    let bytes: Int
    let digest: Data
    let audio: Bool

    init(_ fp: Fingerprint, bytes: Int, audio: Bool = false) {
        width = fp.width
        height = fp.height
        digest = fp.digest
        self.bytes = bytes
        self.audio = audio
    }

    func quality(edited: Bool) -> PhotoQuality {
        PhotoQuality(width: width, height: height, edited: edited, bytes: bytes)
    }
}

struct PairRecord: Codable, Equatable {
    let identity: String
    var target: String
    var members: [String]
    var audio: Bool
    var status: Status
    var revisions: [String: String] = [:]
    var covered: [String: String] = [:]
    // A legacy members list describes inputs, not verified cleanup candidates.
    var candidateIDs: [String]?
    var protectedIDs: [String]?
    var details: [String: PhotoDetail]?
    // Only the v1 pending-write format uses this field. Live pair history never sets it.
    var upgrade: PhotoUpgrade?
    var replacedEdits: [String]?
    enum Status: String, Codable { case verify, complete, retained, deleted }

    mutating func invalidateVerification() {
        covered.removeAll()
        revisions.removeAll()
        candidateIDs = nil
        protectedIDs = nil
        details = nil
        status = .verify
    }

    mutating func finishReview(_ candidates: [Asset], total: Int) {
        members = candidates.map(\.id)
        candidateIDs = members
        if candidates.count < total { status = .retained }
        else { status = candidates.isEmpty ? .complete : .verify }
    }

    mutating func confirmRemoval() {
        if status != .retained { status = .complete }
        candidateIDs = []
        for id in members {
            revisions[id] = nil
            details?[id] = nil
        }
    }
}

// A review involving undated Live Photos expires on any change to those assets.
final class UndatedReview: Equatable {
    let check: () throws -> Void
    init?(_ assets: [Asset], library: PhotoLibrary) {
        let ids = Set(assets.filter { $0.revision == nil }.map(\.id))
        guard !ids.isEmpty else { return nil }
        check = library.changeCheck(for: ids)
    }

    static func == (lhs: UndatedReview, rhs: UndatedReview) -> Bool { lhs === rhs }
}

struct CleanupGroup: Equatable, Identifiable {
    enum Evidence: Equatable {
        case photo(PhotoUpgrade, details: [String: PhotoDetail])
        case live(PairRecord, natives: [Asset], undated: UndatedReview? = nil)
    }

    let target: Asset
    let old: [Asset]
    let evidence: Evidence
    var id: String { target.id }

    var details: [String: PhotoDetail] {
        switch evidence {
        case .photo(_, let details): return details
        case .live(let pair, _, _): return pair.details ?? [:]
        }
    }

    static func validate(_ groups: [Self], confirmingEdits: Bool) throws {
        let targets = Set(groups.map(\.target.id))
        var pairs = Set<String>()
        var seen = Set<String>()
        guard !groups.isEmpty, targets.count == groups.count else { throw SyncProblem("清理范围重复或为空") }
        for group in groups {
            guard !group.old.isEmpty, confirmingEdits || !group.old.contains(where: \.edited),
                  group.old.allSatisfy({ !targets.contains($0.id) && seen.insert($0.id).inserted }) else {
                throw SyncProblem("清理范围已变化")
            }
            switch group.evidence {
            case let .photo(upgrade, details):
                guard group.target.isStandalonePhoto, details[group.target.id] != nil,
                      group.old.allSatisfy({ $0.isStandalonePhoto && upgrade.old[$0.id] != nil && details[$0.id] != nil }) else {
                    throw SyncProblem("替代照片的核验信息已变化")
                }
            case let .live(pair, natives, undated):
                guard pairs.insert(pair.identity).inserted, group.target.id == pair.target,
                      pair.candidateIDs == pair.members, group.old.count == pair.members.count,
                      Set(group.old.map(\.id)) == Set(pair.members),
                      group.target.live, natives.contains(group.target),
                      group.old.filter(\.live).allSatisfy({ natives.contains($0) && pair.details?[$0.id] != nil }),
                      group.target.revision != nil || (natives.count > 1 && undated != nil),
                      natives.allSatisfy({ $0.revision != nil || undated != nil }),
                      group.old.allSatisfy({ !$0.edited || pair.replacedEdits?.contains($0.id) == true }) else {
                    throw SyncProblem("实况照片的核验信息已变化")
                }
            }
        }
    }
}

struct Import {
    var files: [SourceFile]
    var photo: Resource?
    var video: Resource?
    var previous = [Asset]()
    var identity: String?
    var audio = false
    var replacing: NativeSnapshot?
    var upgrade: PhotoUpgrade?
    var replacedEdits: [String]?

    // PhotoKit repeats this check inside the change block, including after binding.
    func validateSources() throws {
        for file in files {
            do { try file.validate() }
            catch { throw Issue(stage: .read, file: file, error: error) }
        }
    }
}

// Only valid for a single review or submission. Missing dates never become reusable versions.
struct NativeSnapshot {
    let assets: [String: Asset]
    let undated: UndatedReview?
    func checkChanges() throws { try undated?.check() }

    func checkCurrent(_ lookup: (Asset) throws -> Void) throws {
        for asset in assets.values { try lookup(asset) }
        try checkChanges()
    }

    init(_ natives: [Asset], library: PhotoLibrary) {
        assets = Dictionary(uniqueKeysWithValues: natives.map { ($0.id, $0) })
        undated = UndatedReview(natives, library: library)
    }
}

enum Change {
    case create(Import)
    case remove([CleanupGroup], natives: NativeSnapshot, confirmingEdits: Bool)
}

enum Outcome: Equatable {
    case saved(String?)
    case rejected(String, photosCode: Int? = nil)
    case sourceFailure(Issue)
    case unknown

    init(refusal: Error) {
        if let issue = refusal as? Issue, issue.stage == .read { self = .sourceFailure(issue) }
        else { self = .rejected(refusal.localizedDescription) }
    }
}

protocol PhotoLibrary: AnyObject {
    func catalog() async throws -> [Asset]
    func areSharedAlbumCopies(_ ids: Set<String>) throws -> Bool
    func changeCheck(for ids: Set<String>) -> () throws -> Void
    func lookup(_ id: String) async throws -> Asset?
    func resource(_ asset: Asset, part: Part) async throws -> Resource
    func contentID(_ asset: Asset, part: Part) async throws -> ContentID
    func playable(_ asset: Asset) async throws -> Bool
    func canRetire(_ asset: Asset) async throws -> Bool
    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void, submittedRemoval: @escaping () -> Void) async -> Outcome
}

extension PhotoLibrary {
    func state(of expected: Asset) async throws -> AssetState {
        guard let item = try await lookup(expected.id), item.id == expected.id else { return .missing }
        return item == expected ? .unchanged : .changed(item)
    }
}
