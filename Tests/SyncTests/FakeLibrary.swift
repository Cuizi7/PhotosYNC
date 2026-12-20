import Foundation

final class FakeLibrary: PhotoLibrary {
    struct Item {
        var asset: Asset
        var files: [Part: URL] {
            didSet { asset.parts = Set(files.keys) }
        }

        init(asset: Asset, files: [Part: URL]) {
            self.asset = asset
            self.files = files
            self.asset.parts = Set(files.keys)
        }
    }

    var items = [String: Item]()
    var reportedName: (String) -> String = { $0 }
    var beforeWrite: (() -> Void)?
    var beforeCallback: (() -> Void)?
    var onRead: ((String, Part) -> Void)?
    var result: Outcome?
    var reads = [(id: String, part: Part)]()
    var denied = [String: Set<Part>]()
    var playback = true
    var onPlayback: (() throws -> Void)?
    var sharedIDs: Set<String> = []
    var sharedAlbumCopies: Set<String> = []
    func areSharedAlbumCopies(_ ids: Set<String>) -> Bool { ids.isSubset(of: sharedAlbumCopies) }
    func canRetire(_ asset: Asset) async throws -> Bool { !sharedIDs.contains(asset.id) }
    var reportsSizes = true
    var catalogFailure: Error?
    private(set) var catalogs = 0
    var digestOnly: ((Asset, Part) throws -> ContentID)?
    func contentID(_ asset: Asset, part: Part) async throws -> ContentID {
        if let digestOnly { return try digestOnly(asset, part) }
        return try await resource(asset, part: part).contentID()
    }
    var readFailure: Error?
    var motionFailure: Error?
    var didStart: (() async -> Void)?
    private(set) var lastPlaceholder: String?
    var writes = [[String]]()
    var deletedIDs = [String]()
    var physicalWrites: Int { writes.count }
    private var currentWrites = 0
    private(set) var maximumConcurrentWrites = 0

    @discardableResult
    func add(_ name: String, id: String, paired: String? = nil) -> Asset {
        var asset = Asset(id: id, name: name, kind: name.hasSuffix(".mov") ? .video : .photo,
                          revision: "1", live: paired != nil)
        var files: [Part: URL] = [.original: Fixtures.original(name)]
        if let paired { files[.motion] = Fixtures.original(paired) }
        asset.parts = Set(files.keys)
        items[id] = Item(asset: asset, files: files)
        return asset
    }

    func catalog() async throws -> [Asset] {
        catalogs += 1
        if let catalogFailure { throw catalogFailure }
        return items.values.map { item in
            var asset = item.asset
            if reportsSizes {
                // The fixture URL can retain the size from before an atomic replacement.
                asset.resourceSizes = item.files.compactMapValues { url in
                    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
                }
            }
            return asset
        }.sorted { $0.id < $1.id }
    }
    func changeCheck(for ids: Set<String>) -> () throws -> Void {
        let originals = items.filter { ids.contains($0.key) }.mapValues(\.files)
        return { [self] in
            for (id, files) in originals where items[id]?.files != files { throw StaleAsset() }
        }
    }
    var beforeLookup: ((String) -> Void)?
    func lookup(_ id: String) async throws -> Asset? {
        beforeLookup?(id)
        return items[id]?.asset
    }
    func playable(_ asset: Asset) async throws -> Bool {
        try onPlayback?()
        return playback
    }
    func resource(_ asset: Asset, part: Part) async throws -> Resource {
        reads.append((asset.id, part))
        defer { onRead?(asset.id, part) }
        if let readFailure { throw readFailure }
        if part == .motion, let motionFailure { throw motionFailure }
        guard let item = items[asset.id], asset == item.asset, let file = item.files[part],
              denied[asset.id]?.contains(part) != true else { throw SyncProblem("unavailable") }
        return Resource(file)
    }

    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void, submittedRemoval: @escaping () -> Void) async -> Outcome {
        beforeWrite?()
        guard allowed() else { return .rejected("stopped") }
        if case .create(let upload) = change {
            do { try upload.validateSources() }
            catch { return Outcome(refusal: error) }
        }
        if case .create(let upload) = change, let replacing = upload.replacing {
            do {
                try replacing.checkCurrent {
                    guard items[$0.id]?.asset == $0 else { throw SyncProblem("changed") }
                }
            } catch { return .rejected("native changed") }
        }
        if case .remove(let groups, let natives, _) = change {
            for item in items.values where item.asset.live && groups.contains(where: { $0.target.live }) {
                guard natives.assets[item.asset.id] == item.asset else {
                    return .rejected("native changed")
                }
            }
            for group in groups {
                guard (group.old + [group.target]).allSatisfy({ items[$0.id]?.asset == $0 }) else { return .rejected("stale") }
                if group.old.contains(where: { sharedIDs.contains($0.id) }) { return .rejected("shared") }
            }
            do { try natives.checkChanges() } catch { return .rejected("native changed") }
        }
        currentWrites += 1
        maximumConcurrentWrites = max(currentWrites, maximumConcurrentWrites)
        defer { currentWrites -= 1 }
        switch change {
        case .create(let upload):
            let id = "created-\(writes.count)"
            do { try bind(id) } catch { return .unknown }
            lastPlaceholder = id
            writes.append([upload.photo?.name, upload.video?.name].compactMap { $0 })
            await didStart?()
            if let result { return result }
            let primary = (upload.photo ?? upload.video)!
            let live = upload.photo != nil && upload.video != nil
            var files: [Part: URL] = [.original: primary.url]
            if live { files[.motion] = upload.video?.url }
            let asset = Asset(id: id, name: reportedName(primary.name), kind: upload.photo == nil ? .video : .photo,
                              revision: "1", live: live)
            items[id] = Item(asset: asset, files: files)
            beforeCallback?()
            return .saved(id)
        case .remove(let groups, _, _):
            let old = groups.flatMap(\.old)
            writes.append(old.map(\.id))
            submittedRemoval()
            await didStart?()
            if let result { return result }
            for asset in old {
                items[asset.id] = nil
                deletedIDs.append(asset.id)
            }
            beforeCallback?()
            return .saved(nil)
        }
    }
}
