import Foundation

enum EditedInput {
    case video(ContentID)
    case live(identity: String, photo: ContentID, motion: ContentID)

    static let skipReason = SkipReason.edited.rawValue
}

// An edited output identifies a matching object, never an original pairing.
final class EditedOutputs {
    private unowned let index: LibraryIndex
    private var library: PhotoLibrary { index.library }
    private var videos = [Int?: [Asset]]()
    private var lives = [String?: [Asset]]()

    init(index: LibraryIndex) { self.index = index }

    // Index only after the catalog pass has inspected the edited stills. Missing
    // lengths and pairing identifiers remain candidates, never proof of a match.
    func index(_ catalog: [Asset], store: Store) throws {
        for asset in catalog where asset.inUserLibrary && asset.edited && asset.parts.contains(.edit) {
            try index.check()
            if asset.kind == .video {
                let edit = try store.cached(asset.key, part: .edit, version: asset.revision)
                let size = asset.ambiguousEdit == .edit ? nil : asset.resourceSizes[.edit] ?? edit.content?.byteCount
                videos[size, default: []].append(asset)
            } else if asset.live && asset.parts.contains(.editMotion) {
                let edit = try store.cached(asset.key, part: .edit, version: asset.revision)
                lives[asset.ambiguousEdit == .edit ? nil : edit.info?.liveID, default: []].append(asset)
            }
        }
    }

    func hasLive(_ identity: String) -> Bool {
        lives[identity] != nil || lives[nil] != nil
    }

    func mayMatchHalf(_ identity: String, inputs: [Candidate]) -> Bool {
        func accepts(_ asset: Asset) -> Bool {
            inputs.contains { item in
                let part: Part = item.file.kind == .photo ? .edit : .editMotion
                return asset.resourceSizes[part].map { $0 == item.file.byteCount } ?? true
            }
        }
        return lives[identity]?.contains(where: accepts) == true || lives[nil]?.contains(where: accepts) == true
    }

    func target(_ input: EditedInput, read: (Asset, Part) async throws -> ContentID) async throws -> Asset? {
        switch input {
        case let .live(identity, _, _):
            let candidates = (lives[identity] ?? []) + (lives[nil] ?? [])
            return try await match(input, among: candidates, read: read)
        case .video(let content):
            let known = videos[content.byteCount] ?? []
            let unknown = videos[nil] ?? []
            let unmeasured = Set(unknown.map(\.id))
            var measured = Set<String>()
            defer {
                if !measured.isEmpty { videos[nil] = unknown.filter { !measured.contains($0.id) } }
            }
            return try await match(input, among: known + unknown) { asset, part in
                let id = try await read(asset, part)
                if asset.revision != nil, unmeasured.contains(asset.id) {
                    self.videos[id.byteCount, default: []].append(asset)
                    measured.insert(asset.id)
                }
                return id
            }
        }
    }

    func match(_ input: EditedInput, among candidates: [Asset],
               read: (Asset, Part) async throws -> ContentID) async throws -> Asset? {
        var failure: Error?
        for asset in candidates where asset.inUserLibrary && asset.edited && asset.parts.contains(.edit) {
            try index.check()
            let parts: [(Part, ContentID)]
            switch input {
            case .video(let video):
                guard asset.kind == .video, !asset.live else { continue }
                parts = [(.edit, video)]
            case let .live(_, photo, motion):
                guard asset.live, asset.kind == .photo, asset.parts.contains(.editMotion) else { continue }
                parts = [(.edit, photo), (.editMotion, motion)]
            }
            guard parts.allSatisfy({ part, id in
                asset.resourceSizes[part].map { $0 == id.byteCount } ?? true
            }) else { continue }
            var matched = [ContentID]()
            do {
                if index.presence(of: asset.id) == .unknown { continue }
                guard !index.changes.isInvalid(asset.id) else { throw StaleAsset() }
                let observed = UndatedReview([asset], library: library)
                var matches = true
                for (part, id) in parts {
                    guard asset.ambiguousEdit != part else {
                        throw SyncProblem("图库编辑输出有多个同类资源", code: .unverified)
                    }
                    let actual = try await read(asset, part)
                    try index.check()
                    if actual != id { matches = false; break }
                    matched.append(id)
                }
                if matches && asset.live {
                    guard try await library.playable(asset) else {
                        throw SyncProblem("等待确认编辑后的实况照片可播放", code: .unverified)
                    }
                    try index.check()
                }
                guard case .unchanged = try await library.state(of: asset) else { throw StaleAsset() }
                try observed?.check()
                try index.check()
                if matches { return asset }
            } catch let change as StaleAsset {
                try await index.invalidate(asset)
                for digest in matched { index.changes.hold(digest) }
                let related = parts.contains { index.changes.holds($0.1) }
                if index.presence(of: asset.id) == .unknown && !related { continue }
                if case let .live(identity, _, _) = input { index.changes.holdPair(identity) }
                // Another candidate may still prove an exact match.
                if failure == nil { failure = change }
            } catch {
                try SyncInterrupted.propagate(error)
                failure = Issue(stage: .library, path: asset.name.isEmpty ? asset.id : asset.name, error: error)
            }
        }
        if let failure { throw failure }
        return nil
    }
}
