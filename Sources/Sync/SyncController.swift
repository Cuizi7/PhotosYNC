import Foundation
import Combine

enum Trigger: String { case start, manual, added, timer, wake, recovered, cleanup }

final class RunPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    let id: String
    let cleanup: [CleanupGroup]
    let confirmingEdits: Bool
    let submittedRemoval: () -> Void
    let lateSettlement: (Intent, Outcome) -> Void
    init(id: String, cleanup: [CleanupGroup], confirmingEdits: Bool = false, submittedRemoval: @escaping () -> Void,
         lateSettlement: @escaping (Intent, Outcome) -> Void) {
        self.id = id
        self.cleanup = cleanup
        self.confirmingEdits = confirmingEdits
        self.submittedRemoval = submittedRemoval
        self.lateSettlement = lateSettlement
    }
    func allowed() -> Bool { lock.withLock { open } }
    func stop() { lock.withLock { open = false } }
}

@MainActor
final class SyncController: ObservableObject {
    typealias Run = ([SourceFolder], Int, RunPermit, @escaping (ProgressSnapshot) -> Void) async -> ProgressSnapshot
    @Published private(set) var snapshot = ProgressSnapshot()
    @Published private(set) var sources = [SourceFolder]()
    @Published private(set) var budget = 2 << 30
    @Published private(set) var cleanupNotice: String?
    private(set) var active: Task<Void, Never>?
    private(set) var paused = false
    let store: Store
    let run: Run
    let now: () -> Date
    let log: SyncLog?


    private var permit: RunPermit?
    private(set) var timer: Task<Void, Never>?
    private var scanSchedule = ScanSchedule()
    private let probes: SourceReads
    private let automatic: Bool
    static let budgets = [512, 1024, 2048, 4096, 8192].map { $0 << 20 }

    init(store: Store, log: SyncLog? = nil, now: @escaping () -> Date = Date.init,
         reads: SourceReads = SourceReads(), automatic: Bool = true, run: @escaping Run) throws {
        self.store = store
        self.log = log
        self.now = now
        self.run = run
        self.probes = reads
        self.automatic = automatic
        sources = try store.sources()
        if let raw = try store.setting("budget"), let value = Int(raw), Self.budgets.contains(value) {
            budget = value
        }
        paused = try store.setting("paused") == "1"
        if paused { snapshot.phase = .paused }
    }

    deinit { timer?.cancel(); active?.cancel() }

    var canClean: Bool {
        !paused && active == nil && snapshot.pending == nil && !snapshot.cleanup.isEmpty
    }

    func clean(_ groups: [CleanupGroup], confirmingEdits: Bool = false) {
        guard canClean, groups == snapshot.cleanup else { return }
        guard confirmingEdits || !groups.contains(where: { $0.old.contains(where: \.edited) }) else { return }
        cleanupNotice = nil
        start(.cleanup, cleanup: groups, confirmingEdits: confirmingEdits)
    }

    func request(_ reason: Trigger) {
        guard reason != .cleanup else { return }
        start(reason, cleanup: [])
    }

    private func start(_ reason: Trigger, cleanup: [CleanupGroup], confirmingEdits: Bool = false) {
        guard !paused else { return }
        let started = now()
        guard let (folders, unscanned) = scanSchedule.begin(reason, at: started, running: active != nil,
                                                           sources: sources) else { return }
        timer?.cancel()
        let roundID = UUID().uuidString
        let token = RunPermit(id: roundID, cleanup: cleanup, confirmingEdits: confirmingEdits, submittedRemoval: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.permit?.id == roundID, !self.paused else { return }
                self.snapshot.waitForWrite(.removal, submitted: true)
            }
        }) { [weak self, log] intent, outcome in
            try? log?.settled(intent, outcome: outcome, round: roundID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if intent.kind == .removal {
                    if case .rejected(let message) = outcome { self.cleanupNotice = "清理未完成 · " + message }
                    else { self.cleanupNotice = "系统已确认清理" }
                }
                if !self.paused { self.request(.manual) }
            }
        }
        permit = token
        let prior = snapshot
        let previous = prior.issues.filter { issue in
            if issue.isSourceNotice { return true }
            return unscanned.contains { issue.path.hasPrefix($0.id + "/") }
        }
        snapshot = ProgressSnapshot(cleanup: prior.cleanup)
        snapshot.addIssues(previous)
        let memory = budget
        let report = Reporter { [weak self] update in
            guard let self, self.permit === token, token.allowed() else { return }
            if reason == .cleanup && self.snapshot.pending == .removal { return }
            var merged = update
            merged.cleanup = prior.cleanup
            merged.carryUnconfirmedNotices(previous)
            self.snapshot = merged
        }

        active = Task { [weak self, run] in
            var result = await run(folders, memory, token, report.send)
            guard let self, self.permit === token else { return }
            self.active = nil
            self.permit = nil
            if result.pending != nil {
                result.cleanup = prior.cleanup
                result.carryUnconfirmedNotices(previous)
            }
            if token.allowed() {
                var visible = result
                if reason == .added && result.pending == nil {
                    visible.carryUnconfirmedNotices(previous)
                    if visible.phase == .complete || visible.phase == .partial {
                        visible.finishScan(modelAvailable: true)
                    }
                }
                self.snapshot = visible
                if reason == .cleanup, result.pending == nil {
                    self.cleanupNotice = result.message
                    self.scanSchedule.queueFullScan()
                }
            }
            let finished = self.now()
            if let log = self.log {
                let elapsed = finished.timeIntervalSince(started)
                Task.detached(priority: .utility) {
                    try? log.append(result, round: roundID, elapsed: elapsed, trigger: reason)
                }
            }
            if let next = self.scanSchedule.finish(reason, at: finished, automatic: self.automatic) {
                self.request(next)
            } else { self.schedule() }
        }
    }

    func setSources(_ folders: [SourceFolder]) throws {
        try store.setSources(folders)
        let old = sources
        sources = folders
        if folders.count > old.count && zip(old, folders).allSatisfy({ $0.id == $1.id && $0.enabled == $1.enabled }) {
            guard !paused else { return }
            if scanSchedule.addSources(folders.dropFirst(old.count), running: active != nil) { request(.added) }
        } else {
            settingsChanged()
        }
    }

    func setBudget(_ bytes: Int) throws {
        guard Self.budgets.contains(bytes) else { throw SyncProblem("无效的内存上限") }
        try store.set("budget", String(bytes))
        budget = bytes
        settingsChanged()
    }

    private func settingsChanged() {
        permit?.stop()
        active?.cancel()
        let enabled = Set(sources.filter(\.enabled).map(\.id))
        snapshot.issues.removeAll { $0.isSourceNotice && !enabled.contains($0.path) }
        request(.manual)
    }

    func pause() {
        paused = true
        scanSchedule.clearPending()
        permit?.stop()
        timer?.cancel()
        active?.cancel()
        snapshot.phase = .paused
        do { try store.set("paused", "1") }
        catch { snapshot.message = error.localizedDescription }
    }

    func resume() {
        do { try store.set("paused", "0") }
        catch { snapshot.message = error.localizedDescription; return }
        paused = false
        request(.manual)
    }

    private func schedule() {
        guard automatic, !paused else { return }
        let offline = snapshot.recoveryRoots
        let delay = scanSchedule.checkDelay(at: now(), hasOfflineSources: !offline.isEmpty)
        timer?.cancel()
        timer = Task { [weak self, probes] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !self.paused, self.active == nil else { return }
            if self.scanSchedule.isDue(at: self.now()) {
                self.request(.timer)
                return
            }
            for path in offline {
                let folder = SourceFolder(URL(fileURLWithPath: path, isDirectory: true))
                let recovered = try? await probes.perform(path) {
                    try folder.checkReadable()
                    return true
                }
                guard !Task.isCancelled, !self.paused else { return }
                if recovered == true {
                    self.snapshot.issues.removeAll { $0.isSourceNotice && $0.path == path }
                    self.request(.recovered)
                    return
                }
            }
            self.schedule()
        }
    }
}

private struct ScanSchedule {
    private static let interval: TimeInterval = 1800
    private var due = Date.distantPast
    private var additions = Set<String>()
    private var queued = false

    func isDue(at date: Date) -> Bool { date >= due }

    func checkDelay(at date: Date, hasOfflineSources: Bool) -> TimeInterval {
        max(1, min(due.timeIntervalSince(date), hasOfflineSources ? 60 : Self.interval))
    }

    mutating func queueFullScan() { queued = true }

    mutating func clearPending() {
        queued = false
        additions.removeAll()
    }

    mutating func addSources(_ folders: ArraySlice<SourceFolder>, running: Bool) -> Bool {
        additions.formUnion(folders.lazy.filter(\.enabled).map(\.id))
        return !running && !additions.isEmpty
    }

    mutating func begin(_ reason: Trigger, at date: Date, running: Bool,
                        sources: [SourceFolder]) -> (folders: [SourceFolder], unscanned: [SourceFolder])? {
        if reason == .timer || reason == .wake {
            guard isDue(at: date) else { return nil }
        }
        if running {
            if reason == .manual || reason == .recovered { queueFullScan() }
            return nil
        }

        if reason != .added || due == .distantPast { due = date.addingTimeInterval(Self.interval) }
        if reason == .added {
            let folders = sources.filter { additions.contains($0.id) }
            let unscanned = sources.filter { !additions.contains($0.id) }
            additions.removeAll()
            return (folders, unscanned)
        }
        // Cleanup leaves pending additions for its follow-up scan.
        if reason != .cleanup { additions.removeAll() }
        return (sources, [])
    }

    mutating func finish(_ reason: Trigger, at date: Date, automatic: Bool) -> Trigger? {
        // A full scan covers the timer tick it runs past. A focused scan still owes the full scan.
        if reason != .added && isDue(at: date) { due = date.addingTimeInterval(Self.interval) }
        if queued {
            queued = false
            return .manual
        }
        if reason == .added && automatic && isDue(at: date) { return .timer }
        return additions.isEmpty ? nil : .added
    }
}

private extension ProgressSnapshot {
    mutating func carryUnconfirmedNotices(_ previous: [Issue]) {
        addIssues(previous.filter { notice in
            !sources.contains(where: { $0.sourceID == notice.path && $0.state != .checking })
        })
    }
}

// Coalesce before hopping to the main actor, even for a six-figure catalog.
// The single round invokes send serially.
private final class Reporter {
    private var deadline = Date.distantPast
    private var stage: ProgressSnapshot.Stage?
    private var knownTotal = false
    private var unchecked = 0
    private var hasMessage = false
    private let deliver: @MainActor (ProgressSnapshot) -> Void

    init(deliver: @escaping @MainActor (ProgressSnapshot) -> Void) { self.deliver = deliver }

    func send(_ update: ProgressSnapshot) {
        let now = Date()
        let remaining = update.sources.reduce(0) { $0 + ($1.state == .checking ? 1 : 0) }
        guard stage != update.stage || unchecked != remaining || knownTotal != (update.total != nil)
            || hasMessage != (update.message != nil) || now >= deadline else { return }
        hasMessage = update.message != nil
        unchecked = remaining
        stage = update.stage
        knownTotal = update.total != nil
        deadline = now.addingTimeInterval(0.25)
        Task { @MainActor [deliver] in deliver(update) }
    }
}
