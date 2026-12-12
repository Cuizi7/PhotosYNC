import Foundation

enum PairDecision: Equatable { case ordinary, created, covered, later, waiting }
struct PairGroup {
    let id: String
    let inputs: [Candidate]
}
struct CleanupSummary {
    var imported = 0
    var retired = 0
    var issues: [Issue] = []
}
enum SyncInterrupted: Error { case uncertain, libraryChanged }

final class LivePhoto {
    let index: LibraryIndex
    let writer: LibraryWriter
    let allowed: () -> Bool
    init(_ index: LibraryIndex, writer: LibraryWriter, allowed: @escaping () -> Bool) {
        self.index = index
        self.writer = writer
        self.allowed = allowed
    }

    private var store: Store { writer.store }
    private var library: PhotoLibrary { writer.library }

    func resolve(_ inputs: [Candidate]) async throws -> PairDecision {
        guard let id = inputs.first?.info.liveID else { return .ordinary }
        let members = index.members(of: id)
        let native = members.filter(\.live)
        let known = try store.pair(id)
        if let known, known.status == .deleted || index.assets[known.target] == nil {
            return .covered // Respect a prior external deletion.
        }
        if let target = native.first {
            guard native.count == 1, known == nil || known?.target == target.id else { return .waiting }
            var record = known ?? PairRecord(identity: id, target: target.id, members: [], audio: false, status: .verify)
            if let revision = target.revision, record.revisions[target.id] == revision,
               inputs.allSatisfy({ record.covered[$0.file.fileKey] == $0.file.stamp }) {
                return .covered
            }
            if record.revisions[target.id] != target.revision { record.covered.removeAll() }
            for input in inputs {
                try check()
                let part: Part = input.info.kind == .photo ? .original : .motion
                let original = try await library.resource(target, part: part)
                try input.file.validate()
                guard try equalBytes(Resource(input.file.url), original) else { return .waiting }
                record.covered[input.file.fileKey] = input.file.stamp
            }
            record.audio = record.audio || inputs.contains(where: { $0.info.hasAudio })
            record.status = .verify
            try store.save(record)
            return .covered
        }
        let kinds = Set(inputs.map(\.info.kind) + members.map(\.kind))
        if kinds.count < 2 { return .ordinary }
        guard known == nil, !index.hasUnknownNative else { return .waiting }
        if !members.isEmpty { return .later }
        guard inputs.count == 2 else { return .waiting }
        try await create(id, inputs, [])
        return .created
    }

    func finish(_ groups: [PairGroup]) async throws -> CleanupSummary {
        var result = CleanupSummary()
        let waiting = Dictionary(grouping: groups, by: \.id).mapValues { $0.flatMap(\.inputs) }
        let ids = Set(index.groups.keys).union(waiting.keys)
        for identity in ids.sorted() {
            try check()
            let items = index.members(of: identity)
            let singles = items.filter { !$0.live }
            let sources = waiting[identity] ?? []
            do {
                var record = try store.pair(identity)
                if let previous = record {
                    if previous.status == .deleted { continue }
                    if index.assets[previous.target] == nil ||
                       (previous.status == .verify && previous.members.contains { index.assets[$0] == nil }) {
                        record?.status = .deleted
                        try store.save(record!)
                        continue
                    }
                }
                if !items.contains(where: \.live), record == nil,
                   Set(singles.map(\.kind) + sources.map(\.info.kind)).count == 2 {
                    guard !index.hasUnknownNative else { throw SyncProblem("等待核对已有实况照片") }
                    try await create(identity, sources, singles)
                    result.imported += sources.count
                    record = try store.pair(identity)
                }
                guard !singles.isEmpty || record?.status == .verify else { continue }
                let targets = index.members(of: identity).filter(\.live)
                guard targets.count == 1, let target = targets.first, record == nil || record?.target == target.id else {
                    throw SyncProblem("无法确认唯一的完整实况照片")
                }
                result.retired += try await verify(identity, target, singles, record)
            } catch let error as SyncInterrupted { throw error }
            catch let error as StorageError { throw error }
            catch is CancellationError { throw CancellationError() }
            catch {
                result.issues.append(Issue(stage: .verify, path: singles.first?.name ?? sources.first?.file.name ?? identity,
                                           reason: error.localizedDescription))
            }
        }
        return result
    }

    private func check() throws {
        try Task.checkCancellation()
        if !allowed() { throw CancellationError() }
    }

    private func component(_ id: String, kind: MediaKind, inputs: [Candidate], old: [Asset]) async throws -> Resource {
        try check()
        let files = inputs.filter { $0.info.kind == kind }
        let originals = old.filter { $0.kind == kind }
        guard files.count <= 1, originals.count <= 1 else { throw SyncProblem("同一实况照片存在多个版本") }
        if let file = files.first?.file { try file.validate() }
        if let asset = originals.first {
            let resource = try await library.resource(asset, part: .original)
            if let input = files.first, try !equalBytes(Resource(input.file.url), resource) {
                throw SyncProblem("来源和图库的同一配对资源内容不同")
            }
            return resource
        }
        guard let file = files.first else { throw SyncProblem("配对缺少原件") }
        return Resource(file.file.url)
    }

    private func create(_ id: String, _ inputs: [Candidate], _ old: [Asset]) async throws {
        let photo = try await component(id, kind: .photo, inputs: inputs, old: old)
        let video = try await component(id, kind: .video, inputs: inputs, old: old)
        let still = try await Media.inspect(photo.url, kind: .photo)
        let motion = try await Media.inspect(video.url, kind: .video, native: true)
        guard still.liveID == id, motion.liveID == id else { throw SyncProblem("配对资源的标识已变化") }
        try check()
        let upload = Import(files: inputs.map(\.file), photo: photo, video: video, previous: old,
                            identity: id, audio: motion.hasAudio)
        let target = try await writer.create(upload, allowed: allowed)
        var analysis = Analysis(info: still)
        if let candidate = inputs.first(where: { $0.info.kind == .photo }) {
            analysis.print = candidate.analysis.print
        } else if let asset = old.first(where: { $0.kind == .photo }) {
            let saved = try store.cached(asset.key, part: .original, version: asset.revision)
            if saved.visualReady { analysis.print = saved.previous }
        }
        try index.register(target, analysis: analysis)
    }

    private func verify(_ id: String, _ target: Asset, _ singles: [Asset], _ previous: PairRecord?) async throws -> Int {
        let revisions = Dictionary(uniqueKeysWithValues: (singles + [target]).compactMap { asset in
            asset.revision.map { (asset.id, $0) }
        })
        if previous?.status == .retained, previous?.revisions == revisions,
           revisions.count == singles.count + 1 { return 0 }

        try check()
        guard target.revision != nil, try await library.playable(target) else {
            throw SyncProblem("等待确认实况照片能正常播放")
        }
        let photo = try await library.resource(target, part: .original)
        let video = try await library.resource(target, part: .motion)
        defer { withExtendedLifetime((photo, video)) {} }
        let still = try await Media.inspect(photo.url, kind: .photo)
        let motion = try await Media.inspect(video.url, kind: .video, native: true)
        guard still.liveID == id, motion.liveID == id, previous?.audio != true || motion.hasAudio else {
            throw SyncProblem("无法确认配对标识和原有音轨")
        }
        var victims: [Asset] = []
        for single in singles where !single.protected && !single.edited && single.revision != nil {
            try check()
            let original = try await library.resource(single, part: .original)
            guard try equalBytes(original, single.kind == .photo ? photo : video) else { continue }
            if single.extraMotion {
                let extra = try await library.resource(single, part: .motion)
                guard try equalBytes(extra, video) else { continue }
            }
            victims.append(single)
        }
        try check()
        var record = PairRecord(identity: id, target: target.id, members: victims.map(\.id),
                                audio: motion.hasAudio, status: .verify)
        record.revisions = revisions
        record.covered = previous?.covered ?? [:]
        if victims.isEmpty {
            record.status = singles.isEmpty ? .complete : .retained
            try store.save(record)
            return 0
        }
        for asset in victims + [target] {
            guard try await library.lookup(asset.id) == asset else { throw SyncProblem("清理前资源已变化") }
        }
        try check()
        let operation = Change.remove(old: victims, keeping: target, pair: record)
        switch try await writer.submit(operation, allowed: allowed) {
        case .saved: return victims.count
        case .unknown: throw SyncInterrupted.uncertain
        case .rejected(let reason): throw SyncProblem(reason)
        }
    }

    private func equalBytes(_ left: Resource, _ right: Resource) throws -> Bool {
        defer { withExtendedLifetime((left, right)) {} }
        let first = try FileHandle(forReadingFrom: left.url)
        defer { try? first.close() }
        let second = try FileHandle(forReadingFrom: right.url)
        defer { try? second.close() }
        while true {
            try check()
            let a = try first.read(upToCount: 1 << 20)
            let b = try second.read(upToCount: 1 << 20)
            if a != b { return false }
            if a == nil { return true }
        }
    }
}
