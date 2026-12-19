import Foundation

enum EditedInput {
    case video(ContentID)
    case live(identity: String, photo: ContentID, motion: ContentID)

    static let skipReason = "与图库编辑版内容相同"
}

// An edited output can explain a skip, but never owns a source or an original pairing.
struct EditedOutputs {
    let library: PhotoLibrary
    let check: () throws -> Void

    func match(_ input: EditedInput, among candidates: [Asset],
               read: (Asset, Part) async throws -> ContentID) async throws -> Asset? {
        var failure: Issue?
        for asset in candidates where asset.inUserLibrary && asset.edited && asset.parts.contains(.edit) {
            try check()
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
            do {
                let observed = UndatedReview([asset], library: library)
                var matches = true
                for (part, id) in parts {
                    guard asset.ambiguousEdit != part else {
                        throw SyncProblem("图库编辑输出有多个同类资源", code: .unverified)
                    }
                    let actual = try await read(asset, part)
                    try check()
                    if actual != id { matches = false; break }
                }
                if matches && asset.live {
                    guard try await library.playable(asset) else {
                        throw SyncProblem("等待确认编辑后的实况照片可播放", code: .unverified)
                    }
                    try check()
                }
                guard try await library.lookup(asset.id) == asset else {
                    throw SyncProblem("图库编辑版本已变化", code: .unverified)
                }
                try observed?.check()
                try check()
                if matches { return asset }
            } catch {
                try SyncInterrupted.propagate(error)
                failure = Issue(stage: .library, path: asset.name.isEmpty ? asset.id : asset.name, error: error)
            }
        }
        if let failure { throw failure }
        return nil
    }
}
