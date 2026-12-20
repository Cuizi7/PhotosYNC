import Foundation

struct LiveVersion {
    let asset: Asset
    let audio: Bool
    let print: Fingerprint?
    let detail: PhotoDetail?
    var originals: LivePhotoVerification.VerifiedTarget?
}

struct LiveSelection {
    let natives: [Asset]
    let snapshot: NativeSnapshot
    let best: LiveVersion
    let versions: [String: LiveVersion]
    var details: [String: PhotoDetail] { versions.compactMapValues(\.detail) }
}

// Only original resources from Photos can establish cleanup eligibility.
struct LivePhotoVerification {
    let index: LibraryIndex

    struct VerifiedTarget {
        let photo: Resource
        let video: Resource
        let still: MediaInfo
        let audio: Bool
    }

    private func eligible(_ asset: Asset, replacedEdits: [String]? = nil) async throws -> Bool {
        guard asset.inUserLibrary, !asset.protected, !asset.edited || replacedEdits?.contains(asset.id) == true,
              asset.live || asset.revision != nil else { return false }
        try index.check()
        return try await index.library.canRetire(asset)
    }

    func verifyTarget(_ id: String, _ target: Asset, audio: Bool) async throws -> VerifiedTarget {
        try index.check()
        guard target.live, target.inUserLibrary, !target.protected,
              try await index.library.playable(target) else { throw SyncProblem("等待确认实况照片能正常播放") }
        try index.check()
        let photo = try await index.resource(target, part: .original)
        try index.check()
        let video = try await index.resource(target, part: .motion)
        try index.check()
        let still = try await Media.inspect(photo.url, kind: .photo)
        let motion = try await Media.inspect(video.url, kind: .video, native: true)
        guard still.liveID == id, motion.liveID == id, !audio || motion.hasAudio else {
            throw SyncProblem("无法确认配对标识和原有音轨")
        }
        return VerifiedTarget(photo: photo, video: video, still: still, audio: motion.hasAudio)
    }

    // Keep both original resources only when a sole target can serve an exact comparison.
    private func version(_ id: String, _ asset: Asset, _ previous: PairRecord?,
                         visual: Bool, sole: Bool, submitting: Bool) async throws -> LiveVersion {
        let cached = try index.store.cached(asset.key, part: .original, version: asset.revision)
        let audio = previous?.target == asset.id && previous?.audio == true
        if !submitting, let revision = asset.revision, let previous, previous.revisions[asset.id] == revision,
           let details = previous.details {
            if !visual, previous.target == asset.id, details[asset.id] == nil {
                return LiveVersion(asset: asset, audio: audio, print: nil, detail: nil)
            }
            if let detail = details[asset.id], cached.visualReady, let saved = cached.previous,
               saved.digest == detail.digest {
                return LiveVersion(asset: asset, audio: detail.audio, print: saved, detail: detail)
            }
        }
        if visual && !cached.visualReady && cached.limitedAt >= index.budget { throw MediaError.overBudget }
        let verified = try await verifyTarget(id, asset, audio: audio)
        var fp: Fingerprint?
        var detail: PhotoDetail?
        if visual {
            guard let value = try await index.fingerprint(verified.photo.url, previous: cached.previous) else {
                throw SyncProblem("无法核对实况照片的静态画面", code: .unverified)
            }
            fp = value
            detail = PhotoDetail(value, bytes: try verified.photo.byteCount() + verified.video.byteCount(), audio: verified.audio)
        }
        try await index.requireCurrent(asset)
        // Manual cleanup needs the identity of the reviewed version. Never relabel
        // old content hashes or visual results when Photos changes its revision.
        if !submitting, let revision = asset.revision, cached.info == nil {
            try index.store.saveInfo(verified.still, key: asset.key, part: .original, version: revision)
        }
        return LiveVersion(asset: asset, audio: verified.audio, print: fp, detail: detail, originals: sole && !visual ? verified : nil)
    }

    func select(_ id: String, _ catalog: [Asset], _ previous: PairRecord?, visual: Bool,
                submitting: Bool = false) async throws -> LiveSelection {
        // Resolve membership before deciding whether we need visual evidence.
        // A pending save may change while other members load, so look it up last,
        // immediately before its own check. It cannot silently drop out.
        let pending = !submitting && previous?.status == .verify ? previous?.target : nil
        var natives = [Asset]()
        for listed in catalog {
            if submitting || listed.id == pending {
                natives.append(listed)
            } else if let current = try await index.reviewAsset(listed) {
                guard current.live else { throw StaleAsset() }
                natives.append(current)
            } else if listed.id == previous?.target {
                throw StaleAsset()
            }
        }
        guard !natives.isEmpty else { throw StaleAsset() }
        var snapshot = NativeSnapshot(natives, library: index.library)
        var versions = [String: LiveVersion]()
        var best: LiveVersion?
        for slot in natives.indices {
            try index.check()
            let listed = natives[slot]
            if listed.id == pending {
                guard let current = try await index.reviewAsset(listed), current.live else { throw StaleAsset() }
                if current != listed {
                    natives[slot] = current
                    let updated = NativeSnapshot(natives, library: index.library)
                    try snapshot.checkChanges()
                    snapshot = updated
                }
            }
            let asset = natives[slot]
            guard asset.inUserLibrary && !asset.protected else { continue }
            var evidence = previous
            if !submitting, index.assets[asset.id] != asset { evidence?.invalidateVerification() }
            let value = try await version(id, asset, evidence, visual: visual || natives.count > 1,
                                          sole: natives.count == 1, submitting: submitting)
            versions[asset.id] = value
            if let incumbent = best, let a = incumbent.detail, let b = value.detail {
                let kept = a.quality(edited: incumbent.asset.edited)
                let next = b.quality(edited: asset.edited)
                if kept > next || (kept == next && asset.id != previous?.target) { continue }
            }
            best = value
        }
        try snapshot.checkChanges()
        guard let best else {
            if !submitting && catalog != natives { throw StaleAsset() }
            throw SyncProblem("没有可确认的主图库实况照片", code: .unverified)
        }
        return LiveSelection(natives: natives, snapshot: snapshot, best: best, versions: versions)
    }

    private func covered(_ old: Asset, in selection: LiveSelection, id: String,
                         resources: inout VerifiedTarget?, details: inout [String: PhotoDetail]) async throws -> Bool {
        try index.check()
        let best = selection.best
        if old.live {
            guard let copy = selection.versions[old.id]?.print, let fp = best.print else { return false }
            return Matching.covers(fp, source: copy, edited: old.edited)
        }
        let original = try await index.resource(old, part: .original)
        if old.kind == .photo && !old.extraMotion, let target = best.print {
            guard try await Media.inspect(original.url, kind: .photo).liveID == id,
                  let fp = try await index.fingerprint(original.url, previous: index.originalPrint(of: old)),
                  Matching.covers(target, source: fp, edited: old.edited) else { return false }
            details[old.id] = PhotoDetail(fp, bytes: try original.byteCount())
            return true
        }
        // The motion exception applies only between complete Live Photos.
        if resources == nil { resources = try await verifyTarget(id, best.asset, audio: best.audio) }
        guard let target = resources,
              try original.hasSameBytes(as: old.kind == .photo ? target.photo : target.video,
                                        allowed: index.allowed) else { return false }
        guard old.extraMotion else { return true }
        try index.check()
        let extra = try await index.resource(old, part: .motion)
        return try extra.hasSameBytes(as: target.video, allowed: index.allowed)
    }

    private func conflict(_ asset: Asset) -> Issue {
        Issue(stage: .verify, path: asset.name, reason: "同一配对的静态画面或尺寸不匹配，已保留", code: .pairConflict)
    }

    struct Exclusions {
        var protected = Set<String>()
        var unavailable = Set<String>()

        func contains(_ item: Asset) -> Bool {
            protected.contains(item.id) || unavailable.contains(item.id)
        }
    }

    func exclusions(_ items: [Asset], replacedEdits: [String]? = nil, issues: inout [Issue]) async throws -> Exclusions {
        var result = Exclusions()
        for item in items {
            do {
                if try await !eligible(item, replacedEdits: replacedEdits) { result.protected.insert(item.id) }
            } catch is StaleAsset {
                index.changes.deferDecision()
                result.unavailable.insert(item.id)
            } catch is CancellationError { throw CancellationError() }
            catch let error as LibraryUnavailable { throw error }
            catch let error as StorageError { throw error }
            catch {
                result.unavailable.insert(item.id)
                issues.append(Issue(stage: .verify, path: item.name, error: error))
            }
        }
        return result
    }

    // A saved selection speeds up display only. A click always rereads the originals.
    func review(_ id: String, _ selection: LiveSelection, _ singles: [Asset],
                _ previous: PairRecord?, singlesExcluded: Exclusions, issues: inout [Issue]) async throws -> CleanupGroup? {
        let best = selection.best
        let target = best.asset
        let natives = selection.natives
        let undated = selection.snapshot.undated
        if natives.count == 1 && target.revision == nil && !singles.isEmpty {
            throw SyncProblem("缺少修改时间，暂不清理独立项目", code: .unverified)
        }
        let others = (natives.filter { $0.id != target.id } + singles).sorted { $0.id < $1.id }
        let revisions = Dictionary(uniqueKeysWithValues: (others + [target]).compactMap { asset in
            asset.revision.map { (asset.id, $0) }
        })
        let replacedEdits = previous?.target == target.id ? previous?.replacedEdits : nil
        let copies = try await exclusions(others.filter(\.live), replacedEdits: replacedEdits, issues: &issues)
        let protected = copies.protected.union(singlesExcluded.protected)
        let unavailable = copies.unavailable.union(singlesExcluded.unavailable)
        if let record = previous, record.target == target.id, let saved = record.details,
           selection.details.allSatisfy({ saved[$0.key] == $0.value }),
           let ids = record.candidateIDs, record.revisions == revisions, revisions.count == others.count + 1,
           unavailable.isEmpty, record.protectedIDs == protected.sorted() {
            let candidates = Set(ids)
            let old = others.filter { candidates.contains($0.id) && !protected.contains($0.id) }
            if old.count == ids.count {
                if !old.isEmpty { try await index.requireCurrent(target) }
                for item in others where item.live && !protected.contains(item.id) && !candidates.contains(item.id) {
                    issues.append(conflict(item))
                }
                return old.isEmpty ? nil : CleanupGroup(target: target, old: old, evidence: .live(record, natives: natives))
            }
        }
        var details = selection.details
        var resources = best.originals
        var candidates = [Asset]()
        var record = PairRecord(identity: id, target: target.id, members: [], audio: best.audio, status: .verify)
        record.replacedEdits = replacedEdits
        record.revisions = revisions
        if previous?.target == target.id, let revision = target.revision, previous?.revisions[target.id] == revision {
            record.covered = previous?.covered ?? [:]
        }
        record.protectedIDs = protected.sorted()
        for id in unavailable { record.revisions[id] = nil }
        for item in others where !protected.contains(item.id) && !unavailable.contains(item.id) {
            do {
                guard try await covered(item, in: selection, id: id,
                                        resources: &resources, details: &details) else {
                    if item.live { issues.append(conflict(item)) }
                    continue
                }
                candidates.append(item)
            } catch is StaleAsset {
                index.changes.deferDecision()
                record.revisions[item.id] = nil
            } catch is CancellationError { throw CancellationError() }
            catch let error as LibraryUnavailable { throw error }
            catch let error as StorageError { throw error }
            catch {
                record.revisions[item.id] = nil
                issues.append(Issue(stage: .verify, path: item.name, error: error))
            }
        }
        if !candidates.isEmpty { try await index.requireCurrent(target) }
        try index.check()
        try undated?.check()
        record.details = details
        record.finishReview(candidates, total: others.count)
        if record != previous { try index.store.save(record) }
        return candidates.isEmpty ? nil : CleanupGroup(target: target, old: candidates,
                                                       evidence: .live(record, natives: natives, undated: undated))
    }

    func recheck(_ group: CleanupGroup, pair: PairRecord, natives: [Asset]) async throws {
        let selection = try await select(pair.identity, natives, pair,
                                         visual: group.details[group.target.id] != nil, submitting: true)
        let best = selection.best
        guard best.asset == group.target else { throw SyncProblem("应保留的实况照片已变化，请重新核对") }
        var details = selection.details
        var resources = best.originals
        for asset in group.old {
            guard try await eligible(asset, replacedEdits: pair.replacedEdits),
                  try await covered(asset, in: selection, id: pair.identity,
                                    resources: &resources, details: &details) else {
                throw SyncProblem("旧件或保护状态已变化，请重新核对")
            }
        }
        guard details == pair.details else { throw SyncProblem("核对的原件已变化，请刷新清单") }
    }
}

extension Resource {
    func byteCount() throws -> Int {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw SyncProblem("无法核对原件大小")
        }
        return size
    }

    func hasSameBytes(as other: Resource, allowed: () -> Bool, progressed: () -> Void = {}) throws -> Bool {
        defer { withExtendedLifetime((self, other)) {} }
        // The reference is a Photos original, even when the first handle
        // belongs to a source file with its own retry deadline.
        func reference<T>(_ read: () throws -> T) throws -> T {
            do { return try read() }
            catch { throw Issue(stage: .verify, path: other.name, error: error) }
        }
        let first = try FileHandle(forReadingFrom: url)
        defer { try? first.close() }
        let second = try reference { try FileHandle(forReadingFrom: other.url) }
        defer { try? second.close() }
        while true {
            guard allowed(), !Task.isCancelled else { throw CancellationError() }
            let a = try first.read(upToCount: 1 << 20)
            let b = try reference { try second.read(upToCount: 1 << 20) }
            if a != b { return false }
            if a == nil { return true }
            progressed()
        }
    }
}
