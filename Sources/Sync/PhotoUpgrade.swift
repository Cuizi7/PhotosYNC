import Foundation

// Only candidates directly matched when this particular source won can be
// offered later. A library-wide similarity search never authorizes deletion.
struct PhotoUpgrade: Codable, Equatable {
    let winner: ContentID
    var old: [String: ContentID]
    var verifiedRevision: String?
}

extension Asset {
    var isStandalonePhoto: Bool {
        kind == .photo && !live && !extraMotion && inUserLibrary && !protected && revision != nil
    }
}

struct PhotoUpgradeReview {
    let index: LibraryIndex

    func proposed(_ input: Candidate, replacing ids: [String]) throws -> PhotoUpgrade? {
        guard input.file.kind == .photo, input.info.liveID == nil, let winner = input.analysis.content else { return nil }
        var old = [String: ContentID]()
        for id in ids {
            guard let asset = index.currentAsset(id), asset.isStandalonePhoto,
                  let content = index.signature(asset, .original), content != winner,
                  let info = try index.store.cached(asset.key, part: .original, version: asset.revision).info,
                  info.liveID == nil else { continue }
            old[id] = content
        }
        return old.isEmpty ? nil : PhotoUpgrade(winner: winner, old: old)
    }

    private func original(_ item: Asset, expected: ContentID, fresh: Bool) async throws -> Fingerprint {
        try index.check()
        let cached = try index.store.cached(item.key, part: .original, version: item.revision)
        guard item.isStandalonePhoto else { throw SyncProblem("照片类型或保护状态已变化") }
        if !fresh, cached.content == expected, cached.info?.liveID == nil,
           cached.visualReady, let fp = cached.previous { return fp }
        let file = try await index.resource(item, part: .original)
        defer { withExtendedLifetime(file) {} }
        guard try file.contentID() == expected,
              try await Media.inspect(file.url, kind: .photo).liveID == nil,
              let fp = try await index.fingerprint(file.url, previous: cached.previous) else {
            throw SyncProblem("替代照片原件已变化，保留旧项目", code: .unverified)
        }
        try await index.requireCurrent(item)
        return fp
    }

    private func covers(_ target: Asset, _ winner: Fingerprint, _ old: Asset, _ copy: Fingerprint,
                        _ upgrade: PhotoUpgrade, _ content: ContentID) -> Bool {
        let first = PhotoQuality(winner, edited: target.edited, bytes: upgrade.winner.byteCount)
        let second = PhotoQuality(copy, edited: old.edited, bytes: content.byteCount)
        return first.canReplace(second, score: Matching.similarity(winner, copy))
    }

    func append(to result: inout CleanupSummary) async throws {
        var groups = [(PhotoQuality, CleanupGroup)]()
        for (id, var upgrade) in try index.store.upgrades() {
            guard let listed = index.currentAsset(id) else { continue }
            do {
                guard let target = try await index.reviewAsset(listed), target.isStandalonePhoto else { continue }
                let reread = target != listed || upgrade.verifiedRevision != target.revision
                let winner = try await original(target, expected: upgrade.winner, fresh: reread)
                if reread {
                    upgrade.verifiedRevision = target.revision
                    try index.store.saveUpgrade(upgrade, target: id)
                }
                var details = [id: PhotoDetail(winner, bytes: upgrade.winner.byteCount)]
                var old = [Asset]()
                for key in upgrade.old.keys.sorted() {
                    guard let prior = index.currentAsset(key), key != id,
                          let content = upgrade.old[key] else { continue }
                    do {
                        guard let asset = try await index.reviewAsset(prior), asset.isStandalonePhoto,
                              try await index.library.canRetire(asset) else { continue }
                        let copy = try await original(asset, expected: content, fresh: asset != prior)
                        guard covers(target, winner, asset, copy, upgrade, content) else { continue }
                        old.append(asset)
                        details[key] = PhotoDetail(copy, bytes: content.byteCount)
                    } catch is StaleAsset {
                        index.changes.deferDecision()
                        continue
                    } catch {
                        try SyncInterrupted.propagate(error)
                        result.issues.append(Issue(stage: .replacement, path: prior.name, error: error))
                    }
                }
                guard !old.isEmpty else { continue }
                try await index.requireCurrent(target)
                let quality = PhotoQuality(winner, edited: target.edited, bytes: upgrade.winner.byteCount)
                groups.append((quality, CleanupGroup(target: target, old: old, evidence: .photo(upgrade, details: details))))
            } catch is StaleAsset {
                index.changes.deferDecision()
                continue
            } catch {
                try SyncInterrupted.propagate(error)
                result.issues.append(Issue(stage: .replacement, path: listed.name, error: error))
            }
        }
        // A target may itself have been superseded while the user was away.
        // Never delete a keeper or infer A matches C just because both match B.
        var used = Set(result.cleanup.flatMap { [$0.target.id] + $0.old.map(\.id) })
        groups.sort { $0.0 == $1.0 ? $0.1.id < $1.1.id : $0.0 > $1.0 }
        for (_, group) in groups where !used.contains(group.target.id) {
            let old = group.old.filter { !used.contains($0.id) }
            guard !old.isEmpty else { continue }
            used.insert(group.target.id)
            used.formUnion(old.map(\.id))
            result.cleanup.append(CleanupGroup(target: group.target, old: old, evidence: group.evidence))
        }
    }

    func recheck(_ group: CleanupGroup, upgrade: PhotoUpgrade) async throws {
        let target = group.target
        let winner = try await original(target, expected: upgrade.winner, fresh: true)
        guard group.details[target.id] == PhotoDetail(winner, bytes: upgrade.winner.byteCount) else {
            throw SyncProblem("保留照片已变化，请重新核对")
        }
        for item in group.old {
            guard let content = upgrade.old[item.id], try await index.library.canRetire(item) else {
                throw SyncProblem("旧照片或保护状态已变化，请重新核对")
            }
            let copy = try await original(item, expected: content, fresh: true)
            guard group.details[item.id] == PhotoDetail(copy, bytes: content.byteCount),
                  covers(target, winner, item, copy, upgrade, content) else {
                throw SyncProblem("照片不再满足清理条件，请重新核对")
            }
        }
    }
}
