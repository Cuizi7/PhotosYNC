import Foundation
import Photos
import os

final class PhotoKitLibrary: PhotoLibrary {
    private var library: PHPhotoLibrary { .shared() }

    private func checkAccess() throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            throw LibraryUnavailable(errorDescription: "需要完整的照片访问权限")
        }
        if let error = library.unavailabilityReason { throw LibraryUnavailable(errorDescription: error.localizedDescription) }
    }

    var fetchOptions: PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        // Shared Album copies must not stand in for originals in the user's library.
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced]
        return options
    }

    func catalog() async throws -> [Asset] {
        try checkAccess()
        let all = PHAsset.fetchAssets(with: fetchOptions)
        var result = [Asset]()
        result.reserveCapacity(all.count)
        for i in 0..<all.count {
            try Task.checkCancellation()
            if let item = autoreleasepool(invoking: { describe(all.object(at: i)) }) { result.append(item) }
        }
        try checkAccess()
        return result
    }

    func lookup(_ id: String) async throws -> Asset? {
        try checkAccess()
        let asset = fetch(id).flatMap(describe)
        try checkAccess()
        return asset
    }

    // A catalog sample saved before Shared Albums were excluded can consist
    // entirely of shared copies. Check only those IDs, never their resources.
    func areSharedAlbumCopies(_ ids: Set<String>) throws -> Bool {
        try checkAccess()
        let options = fetchOptions
        options.includeAssetSourceTypes = .typeCloudShared
        let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: options)
        guard found.count == ids.count else { return false }
        return (0..<found.count).allSatisfy { found.object(at: $0).sourceType == .typeCloudShared }
    }

    private func fetch(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: fetchOptions).firstObject
    }

    private func current(_ expected: Asset) throws -> PHAsset {
        guard let asset = fetch(expected.id), describe(asset) == expected else {
            throw SyncProblem("图库项目已变化，等待重新核对")
        }
        return asset
    }

    private static func isLive(_ asset: PHAsset) -> Bool {
        asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto
    }

    private static func revision(_ asset: PHAsset) -> String? {
        asset.modificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern, radix: 16) }
    }

    func changeCheck(for ids: Set<String>) -> () throws -> Void {
        let token = library.currentChangeToken
        return { [library] in
            for change in try library.fetchPersistentChanges(since: token) {
                let detail = try change.changeDetails(for: .asset)
                guard ids.isDisjoint(with: detail.updatedLocalIdentifiers),
                      ids.isDisjoint(with: detail.insertedLocalIdentifiers),
                      ids.isDisjoint(with: detail.deletedLocalIdentifiers) else {
                    throw SyncProblem("缺少修改时间的实况照片已变化，请重新核对")
                }
            }
        }
    }

    // Check again inside the PhotoKit change block. A new/changed native could
    // have acquired the same pairing identity during a long batch verification.
    private func checkNatives(_ snapshot: NativeSnapshot) throws {
        let all = PHAsset.fetchAssets(with: .image, options: fetchOptions)
        var count = 0
        for index in 0..<all.count {
            let current = autoreleasepool {
                let asset = all.object(at: index)
                guard Self.isLive(asset) else { return true }
                count += 1
                guard let expected = snapshot.assets[asset.localIdentifier] else { return false }
                if let revision = expected.revision { return Self.revision(asset) == revision }
                return describe(asset) == expected
            }
            guard current else { throw SyncProblem("实况照片清单已变化，请刷新后重新核对") }
        }
        guard count == snapshot.assets.count else { throw SyncProblem("实况照片清单已变化，请刷新后重新核对") }
    }

    private func describe(_ asset: PHAsset) -> Asset? {
        guard asset.mediaType == .image || asset.mediaType == .video else { return nil }
        let kind: MediaKind = asset.mediaType == .image ? .photo : .video
        let live = Self.isLive(asset)
        let resources = PHAssetResource.assetResources(for: asset)
        let roles = resources.map(\.type)
        let main = Self.select(.original, for: kind, in: roles)
        let revision = Self.revision(asset)
        var parts: Set<Part> = [.original]
        if roles.contains(kind == .photo ? .fullSizePhoto : .fullSizeVideo) { parts.insert(.edit) }
        if roles.contains(.pairedVideo) { parts.insert(.motion) }
        if kind == .photo && roles.contains(.fullSizePairedVideo) { parts.insert(.editMotion) }
        let ambiguous = [Part.edit, .editMotion].first {
            parts.contains($0) && Self.select($0, for: kind, in: roles) == nil
        }
        var sizes = [Part: Int]()
        if #available(macOS 27, *) {
            sizes = Self.knownSizes(for: kind, roles: roles) { resources[$0].dataSize }
        }
        return Asset(id: asset.localIdentifier, name: main.map { filename(resources[$0]) } ?? "",
                     kind: kind, revision: revision, live: live, edited: asset.hasAdjustments,
                     duration: asset.duration, protected: asset.sourceType != .typeUserLibrary || asset.burstIdentifier != nil,
                     extraMotion: !live && roles.contains(.pairedVideo), inUserLibrary: asset.sourceType == .typeUserLibrary,
                     parts: parts, ambiguousEdit: ambiguous, resourceSizes: sizes)
    }

    private func filename(_ resource: PHAssetResource) -> String {
        if #available(macOS 27, *) { return resource.filename ?? "" }
        return resource.originalFilename
    }

    static func select(_ part: Part, for kind: MediaKind, in roles: [PHAssetResourceType]) -> Int? {
        let role: PHAssetResourceType
        switch part {
        case .original: role = kind == .photo ? .photo : .video
        case .edit: role = kind == .photo ? .fullSizePhoto : .fullSizeVideo
        case .motion, .editMotion:
            guard kind == .photo else { return nil }
            role = part == .motion ? .pairedVideo : .fullSizePairedVideo
        }
        let found = roles.indices.filter { roles[$0] == role }
        return found.count == 1 ? found[0] : nil
    }

    static func knownSizes(for kind: MediaKind, roles: [PHAssetResourceType], bytes: (Int) -> Int?) -> [Part: Int] {
        var sizes = [Part: Int]()
        for part in [Part.original, .edit, .motion, .editMotion] {
            if let index = select(part, for: kind, in: roles), let size = bytes(index) {
                sizes[part] = size
            }
        }
        return sizes
    }

    func resource(_ asset: Asset, part: Part) async throws -> Resource {
        try await readResource(asset, part: part) { resource in
            try await Download(name: filename(resource), space: .shared).read(resource)
        }
    }

    func contentID(_ asset: Asset, part: Part) async throws -> ContentID {
        try await readResource(asset, part: part) { resource in
            try await PhotoResourceRequest(resource).contentID()
        }
    }

    private func readResource<Output>(_ asset: Asset, part: Part,
                                      load: (PHAssetResource) async throws -> Output) async throws -> Output {
        try Task.checkCancellation()
        try checkAccess()
        let resources = PHAssetResource.assetResources(for: try current(asset))
        guard let i = Self.select(part, for: asset.kind, in: resources.map(\.type)) else {
            throw SyncProblem("无法唯一确定照片或视频原件")
        }
        let output: Output
        do {
            output = try await load(resources[i])
        } catch {
            try checkAccess()
            if let e = error as? PHPhotosError, e.code == .accessUserDenied || e.code == .accessRestricted {
                throw LibraryUnavailable(errorDescription: e.localizedDescription)
            }
            throw error
        }
        try Task.checkCancellation()
        try checkAccess()
        _ = try current(asset)
        return output
    }

    func playable(_ asset: Asset) async throws -> Bool {
        try checkAccess()
        let item = try current(asset)
        guard item.mediaSubtypes.contains(.photoLive) else { return false }
        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let (stream, reply) = AsyncThrowingStream<Bool, Error>.makeStream()
        let manager = PHImageManager.default()
        let request = manager.requestLivePhoto(for: item, targetSize: CGSize(width: 320, height: 320),
                                               contentMode: .aspectFit, options: options) { live, info in
            if let error = info?[PHImageErrorKey] as? Error { reply.finish(throwing: error) }
            else if info?[PHImageCancelledKey] as? Bool == true { reply.finish(throwing: CancellationError()) }
            else if info?[PHImageResultIsDegradedKey] as? Bool != true {
                reply.yield(live != nil)
                reply.finish()
            }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(600))
            reply.finish(throwing: SyncProblem("实况照片播放验证超时"))
        }
        defer { deadline.cancel(); manager.cancelImageRequest(request) }
        for try await canPlay in stream { return canPlay }
        throw CancellationError()
    }

    static func roles(_ upload: Import) -> [(PHAssetResourceType, Resource)] {
        var roles: [(PHAssetResourceType, Resource)] = []
        if let photo = upload.photo { roles.append((.photo, photo)) }
        if let video = upload.video { roles.append((upload.photo == nil ? .video : .pairedVideo, video)) }
        return roles
    }

    static func options(_ name: String) -> PHAssetResourceCreationOptions {
        let options = PHAssetResourceCreationOptions()
        options.shouldMoveFile = false
        if !name.isEmpty { options.originalFilename = name }
        return options
    }

    static func safe(_ asset: Asset, roles: [PHAssetResourceType], shared: Bool,
                     allowingEdits: Bool = false) -> Bool {
        guard asset.inUserLibrary, !asset.protected, !shared,
              asset.live || asset.revision != nil else { return false }
        if asset.edited {
            guard allowingEdits, asset.kind == .photo, !asset.extraMotion,
                  roles.filter({ $0 == .photo }).count == 1,
                  roles.filter({ $0 == .pairedVideo }).count == (asset.live ? 1 : 0) else { return false }
            var allowed: Set<PHAssetResourceType> = [.photo, .adjustmentData, .adjustmentBasePhoto, .fullSizePhoto]
            if asset.live { allowed.formUnion([.pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo]) }
            return roles.allSatisfy(allowed.contains) && Set(roles).count == roles.count
        }
        if asset.live || asset.extraMotion {
            return asset.kind == .photo && roles.count == 2 && roles.contains(.photo) && roles.contains(.pairedVideo)
        }
        return roles == [asset.kind == .photo ? .photo : .video]
    }

    private func albums(_ asset: PHAsset) -> [PHAssetCollection] {
        let result = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        return (0..<result.count).map { result.object(at: $0) }
    }

    private func deletable(_ value: Asset, allowingEdits: Bool) throws -> PHAsset? {
        let asset = try current(value)
        let roles = PHAssetResource.assetResources(for: asset).map(\.type)
        let shared = albums(asset).contains { $0.assetCollectionSubtype == .albumCloudShared }
        guard Self.safe(value, roles: roles, shared: shared, allowingEdits: allowingEdits), asset.canPerform(.delete) else { return nil }
        return asset
    }

    func canRetire(_ asset: Asset) async throws -> Bool {
        try checkAccess()
        return try deletable(asset, allowingEdits: true) != nil
    }

    private func victims(_ group: CleanupGroup, confirmingEdits: Bool) throws -> [PHAsset] {
        let target = group.target
        let saved = try current(target)
        let roles = PHAssetResource.assetResources(for: saved).map(\.type)
        switch group.evidence {
        case .photo:
            guard target.isStandalonePhoto, !Self.isLive(saved),
                  Self.select(.original, for: .photo, in: roles) != nil else {
                throw SyncProblem("保留照片的类型或原件已变化")
            }
        case .live:
            guard target.inUserLibrary, !target.protected, saved.sourceType == .typeUserLibrary,
                  saved.mediaSubtypes.contains(.photoLive),
                  Self.select(.original, for: .photo, in: roles) != nil,
                  Self.select(.motion, for: .photo, in: roles) != nil else { throw SyncProblem("实况照片或待清理范围已变化") }
        }
        return try group.old.map { value in
            guard let asset = try deletable(value, allowingEdits: confirmingEdits) else {
                throw SyncProblem("保留含额外内容、共享关系或受保护的旧项")
            }
            return asset
        }
    }

    // The change block and its completion run in order on PhotoKit's queue.
    private final class Attempt: @unchecked Sendable {
        var id: String?
        var refused: Error?
        let change: Change
        init(_ change: Change) { self.change = change }
    }

    func perform(_ change: Change, allowed: @escaping () -> Bool,
                 bind: @escaping (String) throws -> Void, submittedRemoval: @escaping () -> Void) async -> Outcome {
        let attempt = Attempt(change)
        func admit() throws {
            try checkAccess()
            guard allowed() else { throw CancellationError() }
        }
        do { try admit() } catch { return .rejected(error.localizedDescription) }
        return await withCheckedContinuation { completion in
            library.performChanges {
                do {
                    try admit()
                    switch attempt.change {
                    case .create(let upload):
                        let previous = try upload.previous.map(self.current)
                        let albums = Set(previous.flatMap(self.albums).filter {
                            $0.assetCollectionSubtype == .albumRegular && $0.canPerform(.addContent)
                        })
                        try upload.validateSources()
                        try admit()
                        try upload.replacing?.checkCurrent { _ = try self.current($0) }
                        let create = PHAssetCreationRequest.forAsset()
                        guard let placeholder = create.placeholderForCreatedAsset else {
                            throw SyncProblem("未取得新建项目标识")
                        }
                        try bind(placeholder.localIdentifier)
                        try upload.validateSources()
                        try upload.replacing?.checkCurrent { _ = try self.current($0) }
                        try admit()
                        attempt.id = placeholder.localIdentifier
                        for (role, resource) in Self.roles(upload) {
                            create.addResource(with: role, fileURL: resource.url, options: Self.options(resource.name))
                        }
                        if let first = previous.first(where: { $0.mediaType == .image }) ?? previous.first {
                            if let date = first.creationDate { create.creationDate = date }
                            if let location = first.location { create.location = location }
                            create.isFavorite = previous.contains(where: \.isFavorite)
                            create.isHidden = previous.contains(where: \.isHidden)
                            for album in albums {
                                PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                            }
                        }
                    case let .remove(groups, natives, confirmingEdits):
                        try CleanupGroup.validate(groups, confirmingEdits: confirmingEdits)
                        if groups.contains(where: { $0.target.live }) { try self.checkNatives(natives) }
                        let victims = try groups.flatMap { try self.victims($0, confirmingEdits: confirmingEdits) }
                        try natives.checkChanges()
                        try admit()
                        PHAssetChangeRequest.deleteAssets(victims as NSArray)
                        submittedRemoval()
                    }
                } catch { attempt.refused = error }
            } completionHandler: { success, error in
                if let refusal = attempt.refused { completion.resume(returning: Outcome(refusal: refusal)) }
                else if success { completion.resume(returning: .saved(attempt.id)) }
                else { completion.resume(returning: Self.failure(error)) }
            }
        }
    }

    static func failure(_ error: Error?) -> Outcome {
        guard let failure = error as? PHPhotosError else { return .unknown }
        switch failure.code {
        case .userCancelled, .accessRestricted, .accessUserDenied, .invalidResource, .missingResource,
             .changeNotSupported, .requestNotSupportedForAsset, .notEnoughSpace:
            return .rejected(failure.localizedDescription, photosCode: failure.code.rawValue)
        default: return .unknown
        }
    }
}

final class Download: @unchecked Sendable {
    let url: URL
    private let name: String
    private let space: TemporarySpace
    private let file: FileHandle
    private let lock = NSLock()
    private var bytes = 0
    private var failure: Error?

    init(name: String, space: TemporarySpace) throws {
        let suffix = (name as NSString).pathExtension
        let safeExtension = suffix.range(of: "^[a-zA-Z0-9]{1,12}$", options: .regularExpression) == nil ? "" : "." + suffix
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + safeExtension)
        self.name = name
        self.space = space
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw MediaError.invalid }
        file = try FileHandle(forWritingTo: url)
    }

    func receive(_ data: Data) throws {
        try lock.withLock {
            if let failure { throw failure }
            do {
                try space.reserve(data.count, heldByRequest: bytes)
                bytes += data.count
                try file.write(contentsOf: data)
            } catch {
                failure = error
                throw error
            }
        }
    }

    func cancel() { lock.withLock { failure = failure ?? CancellationError() } }

    // Only the physical terminal callback, or the last consumer of a successful
    // download, may remove the file and return its reserved bytes.
    func finish(_ error: Error?) throws -> Resource {
        try lock.withLock {
            let cleanup = { [url, space, bytes] in
                try? FileManager.default.removeItem(at: url)
                space.release(bytes)
            }
            do {
                try file.close()
                if let problem = failure ?? error { throw problem }
                guard bytes > 0 else { throw MediaError.invalid }
                return Resource(url, named: name, release: cleanup)
            } catch { cleanup(); throw error }
        }
    }

    func read(_ resource: PHAssetResource) async throws -> Resource {
        try await PhotoResourceRequest(resource).read(receive: receive, finish: finish, abandon: cancel)
    }
}

struct PhotoResourceRequest {
    typealias Start = (_ received: @escaping (Data) -> Void, _ completed: @escaping (Error?) -> Void) -> () -> Void

    private let start: Start

    init(start: @escaping Start) { self.start = start }

    init(_ resource: PHAssetResource) {
        self.init { receive, complete in
            let manager = PHAssetResourceManager.default()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let token = manager.requestData(for: resource, options: options,
                                            dataReceivedHandler: receive, completionHandler: complete)
            return { manager.cancelDataRequest(token) }
        }
    }

    func contentID() async throws -> ContentID {
        // PhotoKit sends the chunks and completion on a serial queue.
        var hasher = ContentHasher()
        return try await read(receive: { hasher.update($0) }, finish: { error in
            if let error { throw error }
            return try hasher.finish()
        })
    }

    func read<Output>(receive: @escaping (Data) throws -> Void, finish: @escaping (Error?) throws -> Output,
                      abandon: () -> Void = {}) async throws -> Output {
        let (stream, reply) = AsyncThrowingStream<Output, Error>.makeStream()
        let activity = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.systemUptime)
        let cancel = start({ data in
            do {
                try receive(data)
                activity.withLock { $0 = ProcessInfo.processInfo.systemUptime }
            } catch {
                reply.finish(throwing: error)
            }
        }, { error in
            do { reply.yield(try finish(error)); reply.finish() }
            catch { reply.finish(throwing: error) }
        })
        let timeout = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(5))
                if activity.withLock({ ProcessInfo.processInfo.systemUptime - $0 >= 600 }) {
                    reply.finish(throwing: SyncProblem("下载图库原件超时", code: .downloadTimeout))
                    return
                }
            }
        }
        defer { timeout.cancel() }
        do {
            for try await output in stream {
                try Task.checkCancellation()
                return output
            }
            throw CancellationError()
        } catch {
            abandon()
            cancel()
            throw error
        }
    }
}
