import Foundation

final class FakeLibrary: PhotoLibrary {
    struct Item {
        var asset: Asset
        var files: [Part: URL]
    }

    var items = [String: Item]()
    var reportedName: String?
    var beforeWrite: (() -> Void)?
    var beforeCallback: (() -> Void)?
    var onRead: ((String, Part) -> Void)?
    var result: Outcome?
    var reads = [(id: String, part: Part)]()
    var denied = [String: Set<Part>]()
    var playback = true
    var sharedIDs: Set<String> = []
    func canRetire(_ asset: Asset) async throws -> Bool { !sharedIDs.contains(asset.id) }
    var catalogFailure: Error?
    var readFailure: Error?
    var didStart: (() async -> Void)?
    var writes = [[String]]()
    var deletedIDs = [String]()
    var physicalWrites: Int { writes.count }
    private var currentWrites = 0
    private(set) var maximumConcurrentWrites = 0

    @discardableResult
    func add(_ name: String, id: String, paired: String? = nil) -> Asset {
        let asset = Asset(id: id, name: name, kind: name.hasSuffix(".mov") ? .video : .photo,
                          revision: "1", live: paired != nil)
        var files: [Part: URL] = [.original: Fixtures.original(name)]
        if let paired { files[.motion] = Fixtures.original(paired) }
        items[id] = Item(asset: asset, files: files)
        return asset
    }

    func catalog() async throws -> [Asset] {
        if let catalogFailure { throw catalogFailure }
        return items.values.map(\.asset).sorted { $0.id < $1.id }
    }
    func lookup(_ id: String) async throws -> Asset? { items[id]?.asset }
    func playable(_ asset: Asset) async throws -> Bool { playback }
    func resource(_ asset: Asset, part: Part) async throws -> Resource {
        reads.append((asset.id, part))
        onRead?(asset.id, part)
        if let readFailure { throw readFailure }
        guard let item = items[asset.id], asset == item.asset, let file = item.files[part],
              denied[asset.id]?.contains(part) != true else { throw SyncProblem("unavailable") }
        return Resource(file)
    }

    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void) async -> Outcome {
        beforeWrite?()
        guard allowed() else { return .rejected("stopped") }
        if case let .remove(old, target, _) = change,
           !(old + [target]).allSatisfy({ items[$0.id]?.asset == $0 }) { return .rejected("stale") }
        if case let .remove(old, _, _) = change, old.contains(where: { sharedIDs.contains($0.id) }) {
            return .rejected("shared")
        }
        currentWrites += 1
        maximumConcurrentWrites = max(currentWrites, maximumConcurrentWrites)
        defer { currentWrites -= 1 }
        switch change {
        case .create(let upload):
            let id = "created-\(writes.count)"
            do { try bind(id) } catch { return .unknown }
            writes.append([upload.photo?.name, upload.video?.name].compactMap { $0 })
            await didStart?()
            if let result { return result }
            let primary = (upload.photo ?? upload.video)!
            let live = upload.photo != nil && upload.video != nil
            var files: [Part: URL] = [.original: primary.url]
            if live { files[.motion] = upload.video?.url }
            let asset = Asset(id: id, name: reportedName ?? primary.name, kind: upload.photo == nil ? .video : .photo,
                              revision: "1", live: live)
            items[id] = Item(asset: asset, files: files)
            beforeCallback?()
            return .saved(id)
        case .remove(let old, _, _):
            writes.append(old.map(\.id))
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
