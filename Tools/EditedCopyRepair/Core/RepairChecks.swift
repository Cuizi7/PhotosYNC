import Foundation

// Checks specific to this incident, independent of PhotoKit and the command entry point.
enum RepairChecks {
    static func library(_ root: URL, contains resource: URL?) throws {
        let prefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard let resource, resource.isFileURL,
              resource.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(prefix) else {
            throw StorageError("无法确认当前系统图库与检查清单属于同一个图库")
        }
    }

    static func paused(_ store: Store) throws {
        try requireRepair(try store.setting("paused") == "1", "请先暂停并退出 PhotosYNC，切换到修复版后再恢复")
    }

    static func copy(favorite: Bool, albums: Int, caption: String?, keywords: [String]) throws {
        try requireRepair(!favorite && albums == 0 && (caption ?? "").isEmpty && keywords.isEmpty,
                          "副本有收藏、相簿、说明或关键词，保留整批")
    }
}
