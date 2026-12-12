import Foundation

struct Issue: Equatable, Identifiable {
    enum Stage: String { case root = "来源离线", directory = "子目录", read = "读取", write = "保存", library = "图库", verify = "核对实况照片" }
    let stage: Stage
    let path: String
    let reason: String
    var id: String { stage.rawValue + path }
}

struct ProgressSnapshot: Equatable {
    enum Phase: String {
        case preparing = "正在准备", syncing = "正在同步", waiting = "等待恢复"
        case paused = "已暂停", action = "需要处理", complete = "同步完成"
    }
    enum Stage { case library, sources, completion, idle }

    var phase = Phase.preparing
    var stage = Stage.library
    var total: Int?
    var checked = 0
    var retryCount = 0
    var discovered = 0
    var processed = 0
    var imported = 0
    var skipped = 0
    var retired = 0
    var message: String?
    var issues: [Issue] = []
    var decisions: [String: Int] = [:]
    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return Double(checked) / Double(total)
    }
}
