import AVFoundation
import Foundation

enum PendingWrite: String { case create, removal }

struct Issue: Equatable, Identifiable {
    enum Stage: String { case root = "来源离线", stalled = "来源读取", directory = "子目录", read = "读取", write = "保存", library = "图库", verify = "核对实况照片", replacement = "核对替代照片" }
    enum Code: String {
        case other, rootUnavailable, subdirectory, sourceTimeout, sourceBusy, downloadTimeout
        case fileTimeout, fileBusy, fileBackoff, videoRead
        case memoryLimit, memoryBusy, originalLimit, spaceBusy, invalidMedia, modelUnavailable, pairConflict, unverified, importedFileChanged
    }
    let stage: Stage
    let path: String
    let reason: String
    var code: Code = .other
    var systemCodes = [Int]()
    var diagnosticKey: String { ([code.rawValue] + systemCodes.map(String.init)).joined(separator: "/") }
    var isSourceNotice: Bool { stage == .root || stage == .stalled }
    var limited: Bool { code == .memoryLimit || code == .originalLimit }
    var retryable: Bool { !limited && code != .pairConflict && code != .importedFileChanged }
    var id: String { stage.rawValue + path }
}

extension Issue {
    init(stage: Stage, path: String, error: Error) {
        let failure = error as NSError
        if failure.domain == AVFoundationErrorDomain {
            var codes = [failure.code]
            if let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError { codes.append(cause.code) }
            let detail = codes.map(String.init).joined(separator: " / ")
            self.init(stage: stage, path: path, reason: "视频元数据读取失败（AVFoundation \(detail)）",
                      code: .videoRead, systemCodes: codes)
            return
        }
        let code: Code
        switch error {
        case MediaError.invalid: code = .invalidMedia
        case MediaError.unavailable: code = .modelUnavailable
        case MediaError.overBudget: code = .memoryLimit
        case MediaError.memoryBusy: code = .memoryBusy
        case MediaError.originalTooLarge: code = .originalLimit
        case MediaError.spaceBusy: code = .spaceBusy
        default: code = (error as? SyncProblem)?.code ?? .other
        }
        self.init(stage: stage, path: path, reason: error.localizedDescription, code: code)
    }
}

struct SourceProgress: Equatable {
    enum State: String { case checking, reading, finished, offline, stalled, reachable }
    let sourceID: String
    var state = State.checking
    var discovered = 0
    var processed = 0
    var previous = 0
    var imported = 0
    var skipped = 0
    var reasons: [String: Int] = [:]

    // A timeout says nothing about whether the root has been unmounted.
    mutating func stop(_ error: Error) -> Issue {
        let code: Issue.Code
        switch error {
        case let problem as SyncProblem where problem.code == .sourceBusy || problem.code == .sourceTimeout:
            code = problem.code
        case let failure as POSIXError where failure.code == .ETIMEDOUT:
            code = .sourceTimeout
        default:
            code = .rootUnavailable
        }
        state = code == .rootUnavailable ? .offline : .stalled
        reasons[code.rawValue, default: 0] += 1
        return Issue(stage: state == .offline ? .root : .stalled, path: sourceID,
                     reason: error.localizedDescription, code: code)
    }
}

struct ProgressSnapshot: Equatable {
    enum Phase: String {
        case preparing = "正在准备", syncing = "正在同步", waiting = "等待恢复"
        case paused = "已暂停", action = "需要处理", complete = "同步完成", partial = "本轮已结束"
    }
    enum Stage: String { case library, sources, completion, idle }

    var phase = Phase.preparing
    var stage = Stage.library
    var total: Int?
    var checked = 0
    var retryCount = 0
    var discovered: Int { sources.reduce(0) { $0 + $1.discovered } }
    var processed: Int { sources.reduce(0) { $0 + $1.processed } }
    var imported: Int { sources.reduce(0) { $0 + $1.imported } }
    var previous: Int { sources.reduce(0) { $0 + $1.previous } }
    var skipped: Int { sources.reduce(0) { $0 + $1.skipped } }
    // Targets count new Photos assets. Recovered inputs belong to an earlier round.
    var targets = 0
    var recovered = 0
    var retired = 0
    var message: String?
    var issues: [Issue] = []
    var decisions: [String: Int] = [:]
    var cleanup: [CleanupGroup] = []
    var pending: PendingWrite?
    var sources: [SourceProgress] = []
    var limited = 0
    var blockedStage: Stage?
    var conflicts: Int { issues.filter { $0.code == .pairConflict }.count }
    var cleanupCount: Int { cleanup.reduce(0) { $0 + $1.old.count } }

    var recoveryRoots: [String] {
        guard pending == nil else { return [] }
        return issues.compactMap { $0.stage == .root ? $0.path : nil }
    }

    mutating func finishScan(modelAvailable: Bool) {
        if !modelAvailable {
            phase = .action
            message = MediaError.unavailable.localizedDescription
        } else if retryCount > 0 || issues.contains(where: \.retryable) {
            phase = .waiting
        } else if !issues.isEmpty {
            phase = .partial
        } else if sources.isEmpty {
            phase = .action
            message = "请添加或启用来源目录"
        } else {
            phase = .complete
        }
    }

    mutating func addIssues(_ newIssues: [Issue]) {
        limited += newIssues.filter(\.limited).count
        issues += newIssues
    }

    mutating func waitForWrite(_ kind: PendingWrite, submitted: Bool = false) {
        blockedStage = stage
        pending = kind
        phase = .waiting
        stage = .idle
        if kind == .removal {
            message = submitted ? "清理已提交，等待系统返回。新的图库写入暂缓。"
                : "上次清理是否已提交或完成尚未确认。请人工核实，新写入已暂停。"
        } else { message = "上次图库写入尚未确认，已停止新的保存和清理" }
    }
    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return Double(checked) / Double(total)
    }
}
