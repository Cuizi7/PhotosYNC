import Foundation
import Combine

enum Trigger { case start, manual, timer, wake, recovered }

final class RunPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    func allowed() -> Bool { lock.withLock { open } }
    func stop() { lock.withLock { open = false } }
}

@MainActor
final class SyncController: ObservableObject {
    typealias Run = ([SourceFolder], Int, RunPermit, @escaping (ProgressSnapshot) -> Void) async -> ProgressSnapshot
    @Published private(set) var snapshot = ProgressSnapshot()
    @Published private(set) var sources = [SourceFolder]()
    @Published private(set) var budget = 2 << 30
    private(set) var active: Task<Void, Never>?
    private(set) var queued = false
    private(set) var paused = false
    let store: Store
    let run: Run
    let now: () -> Date
    let log: SyncLog?


    private var permit: RunPermit?
    private(set) var timer: Task<Void, Never>?
    private var due = Date.distantPast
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

    func request(_ reason: Trigger) {
        guard !paused else { return }
        if reason == .timer || reason == .wake {
            guard now() >= due else { return }
        }
        if active != nil {
            if reason == .manual || reason == .recovered { queued = true }
            return
        }
        timer?.cancel()
        let token = RunPermit()
        let started = now()
        due = started.addingTimeInterval(1800)
        permit = token
        let previous = snapshot.issues.filter { $0.stage == .root }
        snapshot = ProgressSnapshot(issues: previous)
        let folders = sources
        let memory = budget
        let report = Reporter { [weak self] update in
            guard let self, self.permit === token, token.allowed() else { return }
            var merged = update
            for offline in previous where !merged.issues.contains(where: { $0.id == offline.id }) {
                merged.issues.append(offline)
            }
            self.snapshot = merged
        }

        active = Task { [weak self, run] in
            let result = await run(folders, memory, token, report.send)
            guard let self, self.permit === token else { return }
            self.active = nil
            self.permit = nil
            if token.allowed() { self.snapshot = result }
            if let log = self.log {
                let elapsed = self.now().timeIntervalSince(started)
                Task.detached(priority: .utility) {
                    try? log.append(result, round: UUID().uuidString, elapsed: elapsed)
                }
            }
            if self.queued {
                self.queued = false
                self.request(.manual)
            } else { self.schedule() }
        }
    }

    func setSources(_ folders: [SourceFolder]) throws {
        try store.setSources(folders)
        sources = folders
        settingsChanged()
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
        snapshot.issues.removeAll { $0.stage == .root && !enabled.contains($0.path) }
        request(.manual)
    }

    func pause() {
        paused = true
        queued = false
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
        if due <= now() { due = now().addingTimeInterval(1800) }
        let offline = snapshot.issues.filter { $0.stage == .root }.map(\.path)
        let delay = min(due.timeIntervalSince(now()), offline.isEmpty ? 1800 : 60)
        timer?.cancel()
        timer = Task { [weak self, probes] in
            do { try await Task.sleep(for: .seconds(max(1, delay))) } catch { return }
            guard let self, !self.paused, self.active == nil else { return }
            if self.now() >= self.due {
                self.request(.timer)
                return
            }
            for path in offline {
                let folder = SourceFolder(URL(fileURLWithPath: path, isDirectory: true))
                let recovered = try? await probes.perform(path) {
                    try folder.check()
                    _ = try FileManager.default.contentsOfDirectory(atPath: path)
                    return true
                }
                guard !Task.isCancelled, !self.paused else { return }
                if recovered == true {
                    self.request(.recovered)
                    return
                }
            }
            self.schedule()
        }
    }
}

// Coalesce before hopping to the main actor, even for a six-figure catalog.
// The single round invokes send serially.
private final class Reporter {
    private var deadline = Date.distantPast
    private var stage: ProgressSnapshot.Stage?
    private var knownTotal = false
    private let deliver: @MainActor (ProgressSnapshot) -> Void

    init(deliver: @escaping @MainActor (ProgressSnapshot) -> Void) { self.deliver = deliver }

    func send(_ update: ProgressSnapshot) {
        let now = Date()
        guard stage != update.stage || knownTotal != (update.total != nil) || now >= deadline else { return }
        stage = update.stage
        knownTotal = update.total != nil
        deadline = now.addingTimeInterval(0.25)
        Task { @MainActor [deliver] in deliver(update) }
    }
}
