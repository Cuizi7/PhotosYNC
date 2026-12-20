import AVFoundation
import Foundation

enum PendingWrite: String { case create, removal }

struct Issue: Equatable, Identifiable, LocalizedError {
    enum Stage: String { case access = "来源访问", stalled = "来源读取", directory = "子目录", read = "读取", write = "保存", library = "图库", verify = "核对实况照片", replacement = "核对替代照片" }
    enum Code: String {
        case other, sourceAccess, subdirectory, sourceTimeout, sourceBusy, downloadTimeout
        case fileTimeout, fileBusy, fileBackoff, fileMissing, videoRead
        case memoryLimit, memoryBusy, originalLimit, spaceBusy, invalidMedia, modelUnavailable, pairConflict, unverified, importedFileChanged
        case videoRejected = "videoRejected/3302"
        case videoPreviouslyRejected = "videoPreviouslyRejected/3302"
    }
    let stage: Stage
    let path: String
    let reason: String
    var code: Code = .other
    var systemCodes = [Int]()
    var sourceID: String?
    var errorDescription: String? { reason }
    var diagnosticKey: String { ([code.rawValue] + systemCodes.map(String.init)).joined(separator: "/") }
    var isSourceNotice: Bool { stage == .access || stage == .stalled }
    var needsRootCheck: Bool {
        guard sourceID != nil, stage == .read || stage == .directory else { return false }
        switch code {
        case .fileMissing, .subdirectory, .other, .videoRead, .invalidMedia, .fileTimeout: return true
        default: return false
        }
    }
    var limited: Bool { code == .memoryLimit || code == .originalLimit }
    var retryable: Bool { !limited && code != .pairConflict && code != .importedFileChanged }
    var id: String { stage.rawValue + path }
}

extension Issue {
    init(stage: Stage, file: SourceFile, error: Error) {
        self.init(stage: stage, path: file.fileKey, error: error, sourceID: file.sourceID)
    }

    init(stage: Stage, path: String, error: Error, sourceID: String? = nil) {
        if sourceID != nil, SourceFolder.isMissing(error) {
            self.init(stage: stage, path: path, reason: error.localizedDescription, code: .fileMissing, sourceID: sourceID)
            return
        }
        let failure = error as NSError
        if failure.domain == AVFoundationErrorDomain {
            var codes = [failure.code]
            if let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError { codes.append(cause.code) }
            let detail = codes.map(String.init).joined(separator: " / ")
            self.init(stage: stage, path: path, reason: "视频元数据读取失败（AVFoundation \(detail)）",
                      code: .videoRead, systemCodes: codes, sourceID: sourceID)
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
        self.init(stage: stage, path: path, reason: error.localizedDescription, code: code, sourceID: sourceID)
    }
}

struct SourceProgress: Equatable {
    enum State: String { case checking, reading, finished, offline, stalled, failed, reachable }
    let sourceID: String
    var state = State.checking
    var stopped: Bool { state == .offline || state == .stalled || state == .failed }
    var discovered = 0
    var processed = 0
    var previous = 0
    var imported = 0
    var skipped = 0
}

struct RelationshipPresence: Equatable {
    enum State { case present, missing, unknown }
    let photos: State
    var disk: State
}

struct LibraryChanges: Equatable {
    var refreshed = 0
    var disappeared = 0
    var deferred = 0
}

struct RoundResult: Equatable {
    var libraryChanges = LibraryChanges()
    // Available after a completed pass. Absence of an observation is unknown.
    var relationships = [String: RelationshipPresence]()
    enum Phase: String {
        case preparing = "正在准备", syncing = "正在同步"
        case offline = "等待来源恢复", awaitingPhotos = "等待 Photos 确认"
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
    private(set) var issues: [Issue] = []
    var decisions: [String: Int] = [:]
    var cleanup: [CleanupGroup] = []
    var pending: PendingWrite?
    var sources: [SourceProgress] = []
    private(set) var libraryLimited = 0
    var limited: Int { limitedCount(in: issues) }
    var blockedStage: Stage?
    var conflicts: Int { issues.filter { $0.code == .pairConflict }.count }
    var cleanupCount: Int { cleanup.reduce(0) { $0 + $1.old.count } }

    mutating func finishScan(modelAvailable: Bool, otherSourcesOffline: Bool) {
        if !modelAvailable {
            phase = .action
            message = MediaError.unavailable.localizedDescription
        } else if sources.isEmpty {
            phase = .action
            message = "请添加或启用来源目录"
        } else if otherSourcesOffline && sources.allSatisfy({ $0.state == .offline }) {
            phase = .offline
        } else if sources.contains(where: { $0.state == .offline }) || retryCount > 0 || libraryChanges.deferred > 0 || !issues.isEmpty {
            phase = .partial
        } else {
            phase = .complete
        }
    }

    mutating func failSource(at slot: Int, with issue: Issue) {
        sources[slot].state = issue.stage == .stalled ? .stalled : .failed
        record(issue)
    }

    // Library diagnostics are capped, source diagnostics follow the visible folders.
    func limitedCount(in items: [Issue]) -> Int {
        libraryLimited + items.lazy.filter { $0.sourceID != nil && $0.limited }.count
    }

    mutating func record(_ issue: Issue) {
        if issue.sourceID == nil && issue.limited { libraryLimited += 1 }
        issues.append(issue)
    }

    mutating func addIssues(_ newIssues: [Issue]) {
        for issue in newIssues { record(issue) }
    }

    // The library totals count assets, even when both representations failed.
    mutating func recordLibraryIssues(_ failures: [Issue]) {
        if failures.contains(where: \.retryable) { retryCount += 1 }
        if failures.contains(where: \.limited) { libraryLimited += 1 }
        issues.append(contentsOf: failures.prefix(max(0, 100 - issues.count)))
    }

    mutating func waitForWrite(_ kind: PendingWrite, submitted: Bool = false) {
        blockedStage = stage
        pending = kind
        phase = .awaitingPhotos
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

// A focused scan keeps diagnostics for the folders it did not visit.
// Root availability is independent of these diagnostics.
struct SyncIssues: Equatable {
    private(set) var items: [Issue] = []

    func retaining(_ unscanned: [SourceFolder]) -> [Issue] {
        let ids = Set(unscanned.filter(\.enabled).map(\.id))
        return items.filter { $0.isSourceNotice || $0.sourceID.map(ids.contains) == true }
    }

    mutating func replaceNotice(for sourceID: String, with issue: Issue?) {
        items.removeAll { $0.isSourceNotice && $0.sourceID == sourceID }
        if let issue { items.append(issue) }
    }

    mutating func keepEnabled(_ ids: Set<String>) {
        items.removeAll { $0.sourceID.map(ids.contains) == false }
    }
}

// The controller publishes this view of the round. Only the raw round goes to the log.
struct ProgressSnapshot: Equatable {
    var round: RoundResult
    var issues: SyncIssues
    var limited: Int { round.limitedCount(in: issues.items) }
    var conflicts: Int { issues.items.filter { $0.code == .pairConflict }.count }
    private(set) var offlineRoots: Set<String>
    var recoveryRoots: Set<String> { round.pending == nil ? offlineRoots : [] }

    init(_ round: RoundResult = RoundResult(), retaining previous: [Issue] = [], offline: Set<String> = []) {
        self.round = round
        offlineRoots = offline
        for source in round.sources where source.state != .checking {
            if source.state == .offline { offlineRoots.insert(source.sourceID) }
            else { offlineRoots.remove(source.sourceID) }
        }
        guard !previous.isEmpty else {
            issues = SyncIssues(items: round.issues)
            return
        }
        let checked = Set(round.sources.filter { $0.state != .checking }.map(\.sourceID))
        let retained = previous.filter { !$0.isSourceNotice || $0.sourceID.map(checked.contains) != true }
        issues = SyncIssues(items: round.issues + retained)
    }

    mutating func keepEnabled(_ sources: [SourceFolder]) {
        let ids = Set(sources.filter(\.enabled).map(\.id))
        offlineRoots.formIntersection(ids)
        issues.keepEnabled(ids)
    }

    mutating func endOffline(_ id: String, problem: Issue? = nil) {
        offlineRoots.remove(id)
        issues.replaceNotice(for: id, with: problem)
        if round.phase == .offline { round.phase = .partial }
    }
}
