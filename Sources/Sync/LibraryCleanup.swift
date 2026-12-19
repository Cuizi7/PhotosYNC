import Foundation

// This path is entered only for a user-reviewed batch, never during a scan.
struct LibraryCleanup {
    let index: LibraryIndex
    let writer: LibraryWriter

    func submit(_ requested: [CleanupGroup], confirmingEdits: Bool) async throws -> Int {
        try CleanupGroup.validate(requested, confirmingEdits: confirmingEdits)
        try index.check()
        guard try index.store.pending() == nil else { throw SyncInterrupted.uncertain }
        let catalog = try await index.library.catalog()
        try index.check()
        try index.store.checkContinuity(catalog, areSharedAlbumCopies: index.library.areSharedAlbumCopies)
        try index.check()

        let current = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        let natives = requested.contains(where: { $0.target.live }) ? catalog.filter(\.live) : []
        let upgrades = requested.contains(where: { !$0.target.live }) ? try index.store.upgrades() : [:]
        let snapshot = NativeSnapshot(natives, library: index.library)
        var native = [String: [String]]()
        for asset in natives {
            try index.check()
            let id = try await nativeIdentity(asset)
            native[id, default: []].append(asset.id)
        }
        let verification = LivePhotoVerification(index: index)
        for group in requested {
            try index.check()
            guard ([group.target] + group.old).allSatisfy({ current[$0.id] == $0 }) else {
                throw SyncProblem("清理范围已变化，请重新核对")
            }
            switch group.evidence {
            case .photo(let upgrade, _):
                guard upgrades[group.target.id] == upgrade else {
                    throw SyncProblem("照片清理范围已变化，请重新核对")
                }
                try await PhotoUpgradeReview(index: index).recheck(group, upgrade: upgrade)
            case let .live(pair, members, undated):
                guard Set(native[pair.identity] ?? []) == Set(members.map(\.id)),
                      try index.store.pair(pair.identity) == pair,
                      members.allSatisfy({ current[$0.id] == $0 }) else {
                    throw SyncProblem("实况照片清理范围已变化，请重新核对")
                }
                try undated?.check()
                try await verification.recheck(group, pair: pair, natives: members)
            }
        }
        try index.check()
        let change = Change.remove(requested, natives: snapshot, confirmingEdits: confirmingEdits)
        switch try await writer.submit(change, allowed: index.allowed) {
        case .saved: return requested.reduce(0) { $0 + $1.old.count }
        case .unknown: throw SyncInterrupted.uncertain
        case .sourceFailure(let issue): throw issue
        case .rejected(let reason, _): throw SyncProblem(reason)
        }
    }

    private func nativeIdentity(_ asset: Asset) async throws -> String {
        if let revision = asset.revision {
            let cached = try index.store.cached(asset.key, part: .original, version: revision)
            guard let id = cached.info?.liveID else { throw SyncProblem("请先同步以核对新增的实况照片") }
            return id
        }

        // An undated neighbor can rule out a duplicate only with a fresh original.
        let original = try await index.resource(asset, part: .original)
        defer { withExtendedLifetime(original) {} }
        try index.check()
        guard let id = try await Media.inspect(original.url, kind: .photo).liveID else {
            throw SyncProblem("无法确认缺少修改时间的实况照片属于哪个配对，已停止清理")
        }
        return id
    }
}
