import Foundation
import Photos

// This file is not linked into the product or XCTest. The only mutation below is
// one PhotoKit request for precisely the copies whose two-sided proof passed.
struct PhotosRepair {
    let incident: Incident
    let store: Store
    let library = PhotoKitLibrary()
    private var batch: RepairBatch { incident.batch }

    func authorize() async throws {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        try access()
    }

    private func access() throws {
        try requireRepair(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized, "需要完整照片权限")
        if let error = PHPhotoLibrary.shared().unavailabilityReason { throw error }
    }

    // Also bind the system library to the audited package. A cloned library
    // could contain the same UUIDs. Reject temporary or indeterminate URLs.
    private func checkLibrary(_ asset: PHAsset) async throws {
        let root = incident.photos.deletingLastPathComponent().deletingLastPathComponent()
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        let resource: URL? = await withCheckedContinuation { reply in
            asset.requestContentEditingInput(with: options) { input, _ in
                reply.resume(returning: input?.fullSizeImageURL)
            }
        }
        try RepairChecks.library(root, contains: resource)
    }

    private func assets(removed: Bool) throws -> (keepers: [PHAsset], copies: [PHAsset]) {
        try access()
        let ids = batch.entries.flatMap { [$0.keep, $0.copy] }
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced, .typeCloudShared]
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        var items = [String: PHAsset]()
        for i in 0..<found.count {
            let asset = found.object(at: i)
            items[asset.localIdentifier] = asset
        }
        var keepers = [PHAsset](), copies = [PHAsset]()
        for row in batch.entries {
            guard let keeper = items[row.keep], keeper.hasAdjustments, !keeper.isHidden,
                  keeper.sourceType == .typeUserLibrary, keeper.burstIdentifier == nil,
                  keeper.modificationDate?.timeIntervalSinceReferenceDate.bitPattern == UInt64(row.keepVersion, radix: 16)
            else { throw StorageError("保留项已发生变化") }
            let live = row.motion != nil
            let expected: Set<PHAssetResourceType> = live ? [.photo, .pairedVideo] : [.video]
            let preserved = PHAssetResource.assetResources(for: keeper).map(\.type)
            try requireRepair(expected.allSatisfy { role in preserved.filter { $0 == role }.count == 1 } &&
                              keeper.mediaSubtypes.contains(.photoLive) == live, "保留项的原件不完整")
            keepers.append(keeper)
            if removed {
                try requireRepair(items[row.copy] == nil, "副本仍在图库")
                continue
            }
            guard let copy = items[row.copy], !copy.hasAdjustments, !copy.isHidden,
                  copy.sourceType == .typeUserLibrary, copy.burstIdentifier == nil, copy.canPerform(.delete),
                  copy.modificationDate?.timeIntervalSinceReferenceDate.bitPattern == UInt64(row.copyVersion, radix: 16)
            else { throw StorageError("副本缺失、变版或已受保护") }
            guard #available(macOS 27, *) else { throw StorageError("需要在原 Mac 上核验说明与关键词") }
            let albums = PHAssetCollection.fetchAssetCollectionsContaining(copy, with: .album, options: nil)
            let metadata = copy.extendedMetadata
            try RepairChecks.copy(favorite: copy.isFavorite, albums: albums.count,
                                  caption: metadata.caption, keywords: metadata.keywords)
            let actual = PHAssetResource.assetResources(for: copy).map(\.type)
            try requireRepair(actual.count == expected.count && Set(actual) == expected &&
                              copy.mediaSubtypes.contains(.photoLive) == live,
                              "原件角色不完整或含额外内容")
            copies.append(copy)
        }
        try access()
        return (keepers, copies)
    }

    private func probe(removed: Bool) async throws {
        guard let first = try assets(removed: removed).keepers.first(where: { $0.mediaType == .image }) else {
            throw StorageError("缺少用于确认图库的项目")
        }
        try await checkLibrary(first)
    }

    func verifyAndSubmit(apply: Bool) async throws {
        let ids = Set(batch.entries.flatMap { [$0.copy, $0.keep] })
        let unchanged = library.changeCheck(for: ids)
        try await probe(removed: false)
        try await batch.verify(in: library, removed: false)
        try await probe(removed: false)
        try incident.audit(beforeRemoval: true, pending: false)
        try unchanged()
        print("已核对 257 对完整资源、实况可播放性及保护状态。")
        guard apply else { return }

        try RepairChecks.paused(store)
        let backup = incident.directory.appendingPathComponent("before-\(UUID().uuidString).sqlite")
        try RepairBackup.create(from: incident.records, at: backup)
        try requireRepair(try batch.state(in: Store(at: backup, access: .readOnly)) == .ready, "备份与待修复记录不符")
        print("已校验备份 \(backup.path)")
        try batch.begin(in: store)
        try submit(unchanged: unchanged)
        // Record positive confirmation before any other operation. A crash before
        // this point is an unknown submission, never inferred from missing IDs.
        try batch.acknowledge(in: store)
        try await finish()
    }

    private func submit(unchanged: @escaping () throws -> Void) throws {
        var issued = false
        var blocked: Error?
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                do {
                    let copies = try assets(removed: false).copies
                    try requireRepair(copies.count == 129 &&
                                      Set(copies.map(\.localIdentifier)) == Set(batch.entries.map(\.copy)),
                                      "删除范围有变")
                    try incident.audit(beforeRemoval: true, pending: true)
                    try RepairChecks.paused(store)
                    try requireRepair(try batch.state(in: store) == .uncertain, "未决意图已变化")
                    try unchanged()
                    try access()
                    PHAssetChangeRequest.deleteAssets(copies as NSArray)
                    issued = true
                } catch { blocked = error }
            }
        } catch {
            if !issued {
                try batch.reject(in: store)
            } else if case .rejected = PhotoKitLibrary.failure(error) {
                try incident.audit(beforeRemoval: true, pending: true)
                try batch.reject(in: store)
            }
            throw error
        }
        guard issued else {
            try batch.reject(in: store)
            throw blocked ?? StorageError("未发起系统请求")
        }
    }

    func finish() async throws {
        let unchanged = library.changeCheck(for: Set(batch.entries.map(\.keep)))
        try await probe(removed: true)
        try incident.audit(beforeRemoval: false, pending: true)
        try await batch.finish(in: store, library: library) {
            _ = try assets(removed: true)
            try incident.audit(beforeRemoval: false, pending: true)
            try unchanged()
        }
        try incident.checkRemoved()
        try requireRepair(try batch.state(in: store) == .completed, "完成后核对不一致")
        print("系统已确认移除 129 个副本，已还原 257 条来源记录，保留项和结算结果已回读。")
    }
}
