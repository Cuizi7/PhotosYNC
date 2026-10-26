import Foundation
import Photos
import UserNotifications
import PhotoSyncCore

enum ImageMemoryLimit: Int, CaseIterable, Hashable, Sendable {
    case mib512 = 512, gib1 = 1024, gib2 = 2048, gib4 = 4096, gib8 = 8192
    static let preferenceKey = "imageMemoryLimitMiB"
    static let handledKey = "imageMemoryHandledLimitMiB"
    var bytes: Int64 { Int64(rawValue) * 1_048_576 }
    var label: String { self == .mib512 ? "512 MiB" : "\(rawValue / 1024) GiB" }
}

enum RuntimeSourceOperationError: Error, LocalizedError {
    case sourceRemoved
    var errorDescription: String? { "该来源已移除，请重新添加来源目录。" }
}

struct RuntimeState: Sendable {
    var imageMemoryLimit: ImageMemoryLimit = .gib2
    var snapshot = EngineSnapshot()
    var sources: [RegisteredSource] = []
    var authorized = false
    var nextScan: Date?
    /// Blocking initialization/operation headline, with its raw detail kept separately.
    var message: String?
    var messageDetail: String?
    /// Logging is best-effort. A logger outage is visible as a warning but must not make the
    /// global sync status an error or stop the engine.
    var warning: String?
    var warningDetail: String?

    /// Source scans do not own analysis state. Keep the last complete publication
    /// across awaits rather than exposing the engine's default analysis fields.
    mutating func acceptEngineSnapshot(_ engineSnapshot: EngineSnapshot) {
        var combined = engineSnapshot
        // Pause/resume is a runtime command; an engine scan may predate it.
        combined.isPaused = snapshot.isPaused
        combined.indexProgress = snapshot.indexProgress
        combined.indexActivity = snapshot.indexActivity
        combined.livePhotoInventory = snapshot.livePhotoInventory
        combined.livePhotoWork = snapshot.livePhotoWork
        combined.livePhotoActivities = snapshot.livePhotoActivities
        combined.livePhotoIssue = snapshot.livePhotoIssue
        snapshot = combined
    }

}

/// Immutable ownership graph; test factories inject only its physical boundaries.
struct AdvancedRuntimeGraph: Sendable {
    let configuration: DedupConfiguration
    let photos: any PhotosIndexGateway
    let model: any ImageFingerprinting
    let budget: ImageWorkBudget
    let coordinator: PhotosIndexCoordinator
    let service: AdvancedDedupService
    let legacy: LegacySkipReevaluation
    let diagnostics: IndexDiagnostics

    init(store: SyncStore, photos: any PhotosIndexGateway, model: any ImageFingerprinting,
         configuration: DedupConfiguration, executor: ReadExecutor, budget: ImageWorkBudget,
         directory: @escaping SyncEngine.DirectoryFactory, now: @escaping @Sendable () -> Date, logger: RunLogger? = nil, indexDiagnostics: IndexDiagnostics? = nil) {
        self.configuration = configuration; self.photos = photos; self.model = model; self.budget = budget
        diagnostics = indexDiagnostics ?? IndexDiagnostics(sink: { logger?.log($0) })
        logger?.log(["phase": "sqlite-vector-query", "backend": configuration.backend,
            "effectiveMmapBytes": String(store.vectorQueryMmapBytes), "ordinaryCacheKiB": "16384"])
        coordinator = PhotosIndexCoordinator(store: store, photos: photos, fingerprinter: model,
            configuration: configuration, wallNow: now, indexDiagnostics: indexDiagnostics, diagnostics: { logger?.log($0) })
        service = AdvancedDedupService(store: store, photos: photos, coordinator: coordinator,
            fingerprinter: model, configuration: configuration, executor: executor, budget: budget)
        legacy = LegacySkipReevaluation(store: store,
            stamp: { file in try await directory(file.sourceID).stamp(of: file.url) },
            policyVersion: configuration.policyVersion, retryDelaysSeconds: configuration.resources.retryDelaysSeconds, now: now)
    }

    static func load(store: SyncStore, executor: ReadExecutor, directory: @escaping SyncEngine.DirectoryFactory,
                     now: @escaping @Sendable () -> Date, resourceDirectory: URL? = nil,
                     configuration: DedupConfiguration? = nil, logger: RunLogger? = nil,
                     authorized: @escaping @Sendable () -> Bool = { true }) async throws -> AdvancedRuntimeGraph {
        // Compilation/model loading is synchronous Core ML work. Keep it off UI and runtime actors.
        try await loadInBackground {
            let root = try resourceDirectory ?? DedupConfiguration.bundledResourceDirectory()
            let configuration = try configuration ?? DedupConfiguration.loadValidated(resourceDirectory: root)
            let policy = try ModelExecutionPolicy.loadValidated(resourceDirectory: root)
            let selfTest = try ModelSelfTest.loadValidated(resourceDirectory: root, policy: policy)
            let model = try CoreMLFingerprinter(modelURL: root.appendingPathComponent("SSCDLarge.mlpackage"),
                configuration: configuration.fingerprint, policy: policy, selfTest: selfTest, now: now,
                diagnostics: { logger?.log($0) })
            model.setExecutionAuthorization(authorized)
            try Task.checkCancellation()
            // The physical model is prepared by runtime only when image work is eligible.
            try Task.checkCancellation()
            let indexDiagnostics = IndexDiagnostics(sink: { logger?.log($0) })
            let budget = ImageWorkBudget(limits: configuration.resources)
            let photos = PhotoKitGateway(configuration: configuration, imageBudget: budget, livePhotoExecutor: executor, indexDiagnostics: indexDiagnostics, diagnostics: { logger?.log($0) })
            return AdvancedRuntimeGraph(store: store, photos: photos, model: model,
                configuration: configuration, executor: executor, budget: budget, directory: directory, now: now, logger: logger, indexDiagnostics: indexDiagnostics)
        }
    }

    /// Owns the off-actor startup task through actual completion.
    static func loadInBackground(_ operation: @escaping @Sendable () async throws -> AdvancedRuntimeGraph) async throws -> AdvancedRuntimeGraph {
        try Task.checkCancellation()
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try await operation()
        }
        // Cancellation revokes new phases inside Core ML, but awaiting its result still
        // retains ownership through physical return. A valid completed graph is retained.
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

/// Owns one engine and gateway for the entire process. A poisoned gateway is never replaced.
actor SyncRuntime {
    private let imageMemoryPreferences: UserDefaults?
    private var handledImageMemoryLimit: ImageMemoryLimit = .mib512
    private var appliedImageMemoryLimit: ImageMemoryLimit?
    private var applyingImageMemoryLimit = false
    private let imageMemoryFailureSummary = "无法重新安排超限照片的分析，稍后会自动重试。"
    private var engine: SyncEngine?
    private var store: SyncStore?
    private var logger: RunLogger?
    typealias AdvancedFactory = @Sendable (SyncStore, ReadExecutor, @escaping SyncEngine.DirectoryFactory,
                                           @escaping @Sendable () -> Date, RunLogger?) async throws -> AdvancedRuntimeGraph
    private let executor: ReadExecutor
    private let injectedDirectory: SyncEngine.DirectoryFactory?
    private var advancedFactory: AdvancedFactory?
    private let bootstrapFactory: AdvancedFactory?
    private let validatesBundledConfiguration: Bool
    private let configurationLoader: @Sendable (URL) async throws -> DedupConfiguration
    private let notification: (@Sendable (String, String) -> Void)?
    private var advancedGraph: AdvancedRuntimeGraph?
    private var livePhotoInventory: LivePhotoInventoryCoordinator?
    private var livePhotoCompletion: LivePhotoCoordinator?
    private var livePhotoRecoveryReady = false
    private var livePhotoIssue: SourceIssue?
    private let livePhotoMetadata: any LivePhotoMetadataReading
    private var loading: Task<Void, Never>?
    private var advancedWork: Task<Void, Never>?
    private var livePhotoWorkTask: Task<Void, Never>?
    private var livePhotoSourceReadyPending = false
    private var livePhotoProgressGeneration: UInt64 = 0
    private var committedLivePhotoProgressGeneration: UInt64 = 0
    private var nextWorkerProgressUptime: TimeInterval = 0
    private var nextLivePhotoWorkAt: Date?
    private var livePhotoFailureRetry = false
    private var livePhotoDeferrals = 0
    private var manualLivePhotoRetryPending = false
    private var manualIndexReadRetryPending = false
    private var changeObserver: Task<Void, Never>?
    private var advancedLoadAttempted = false
    private var modelRetryAt: Date?
    private var modelRecovery: Task<Void, Error>?
    private var modelPreparationDeferred = false
    private var manualModelRetryPending = false
    private var lastImageEligibility: Bool?
    private var changePending = false
    private var pendingFullChangeSerial: UInt64?
    private var indexEventPending = false
    private var pendingAdvancedScan = false
    private var nextProgressAt: Date?
    private var publishedProgress: IndexProgress?
    private var publishedIndexActivity: IndexActivity = .idle
    private var loggedProgress: IndexProgress?
    private let legacyFailureSummary = "无法读取历史同步记录，稍后会自动重试。"
    private var schedule = ScanSchedule()
    private var round: Task<Void, Never>?
    private var state = RuntimeState()
    private var started = false
    private var bootstrapRetryAt: Date?
    private var stopped = false
    private var loggingWarning: String?
    private var loggingWarningDetail: String?
    private var registeredFailures = Set<UUID>()
    private var lastKnownAuthorization: Bool?
    let logsURL: URL
    private let databaseURL: URL
    private let now: @Sendable () -> Date
    private let authorized: @Sendable () -> Bool
    private let requestAuthorizationAction: @Sendable () async -> Bool
    private let notificationsEnabled: @Sendable () -> Bool
    private let dueRetryQueryFailureSummary = "无法读取本地同步数据库，稍后会自动重试。"

    init(
        store: SyncStore?,
        engine: SyncEngine? = nil,
        executor: ReadExecutor = ReadExecutor(),
        advancedFactory: AdvancedFactory? = nil,
        livePhotoMetadata: (any LivePhotoMetadataReading)? = nil,
        logsURL: URL = URL(fileURLWithPath: "/unused"),
        databaseURL: URL = URL(fileURLWithPath: "/unused"),
        directory: SyncEngine.DirectoryFactory? = nil,
        configurationLoader: @escaping @Sendable (URL) async throws -> DedupConfiguration = { root in
            try await Task.detached(priority: .utility) { try DedupConfiguration.loadValidated(resourceDirectory: root) }.value
        },
        now: @escaping @Sendable () -> Date,
        authorized: @escaping @Sendable () -> Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool = { false },
        notificationsEnabled: @escaping @Sendable () -> Bool = { false },
        notification: (@Sendable (String, String) -> Void)? = nil,
        imageMemoryPreferences: UserDefaults? = nil
    ) {
        self.imageMemoryPreferences = imageMemoryPreferences
        state.imageMemoryLimit = ImageMemoryLimit(rawValue: imageMemoryPreferences?.integer(forKey: ImageMemoryLimit.preferenceKey) ?? 0) ?? .gib2
        handledImageMemoryLimit = ImageMemoryLimit(rawValue: imageMemoryPreferences?.integer(forKey: ImageMemoryLimit.handledKey) ?? 0) ?? .mib512
        self.store = store; self.engine = engine
        self.livePhotoMetadata = livePhotoMetadata ?? LivePhotoMetadataReader(executor: executor)
        self.executor = executor; self.advancedFactory = store == nil ? nil : advancedFactory; self.notification = notification
        bootstrapFactory = advancedFactory
        injectedDirectory = directory
        self.configurationLoader = configurationLoader
        validatesBundledConfiguration = store == nil
        self.now = now; self.authorized = authorized
        self.logsURL = logsURL
        self.databaseURL = databaseURL
        requestAuthorizationAction = requestAuthorization
        self.notificationsEnabled = notificationsEnabled
    }

    func prepareInjectedRuntime() async throws {
        started = true
        try await refreshSources()
    }

    func waitForRound() async {
        while loading != nil || modelRecovery != nil || advancedWork != nil || livePhotoWorkTask != nil || round != nil {
            await loading?.value
            _ = await modelRecovery?.result
            await Task.yield()
            await advancedWork?.value
            await livePhotoWorkTask?.value
            await round?.value
        }
    }

    init() {
        imageMemoryPreferences = .standard
        state.imageMemoryLimit = ImageMemoryLimit(rawValue: UserDefaults.standard.integer(forKey: ImageMemoryLimit.preferenceKey)) ?? .gib2
        handledImageMemoryLimit = ImageMemoryLimit(rawValue: UserDefaults.standard.integer(forKey: ImageMemoryLimit.handledKey)) ?? .mib512
        let sharedExecutor = ReadExecutor()
        executor = sharedExecutor
        injectedDirectory = nil
        livePhotoMetadata = LivePhotoMetadataReader(executor: sharedExecutor)
        notification = nil
        advancedFactory = nil
        bootstrapFactory = nil
        validatesBundledConfiguration = true
        configurationLoader = { root in
            try await Task.detached(priority: .utility) { try DedupConfiguration.loadValidated(resourceDirectory: root) }.value
        }
        now = { Date() }
        authorized = { PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized }
        requestAuthorizationAction = {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        }
        notificationsEnabled = { UserDefaults.standard.bool(forKey: "sourceNotifications") }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoSync", isDirectory: true)
        logsURL = support.appendingPathComponent("Logs", isDirectory: true)
        databaseURL = support.appendingPathComponent("sync.sqlite")
    }

    func setImageMemoryLimit(_ limit: ImageMemoryLimit) async {
        guard !stopped else { return }
        state.imageMemoryLimit = limit
        imageMemoryPreferences?.set(limit.rawValue, forKey: ImageMemoryLimit.preferenceKey)
        await tick()
    }

    /// Handle the setting before scheduling another index batch. A raised budget
    /// must also rearm a failure delivered late by an old-budget physical read.
    private var imageMemoryLimitIsCurrent: Bool {
        !applyingImageMemoryLimit && appliedImageMemoryLimit == state.imageMemoryLimit && handledImageMemoryLimit == state.imageMemoryLimit
    }

    private func applyImageMemoryLimitIfReady() async {
        guard let graph = advancedGraph, let store else { return }
        guard !applyingImageMemoryLimit else { return }
        applyingImageMemoryLimit = true
        defer { applyingImageMemoryLimit = false }
        let selected = state.imageMemoryLimit
        if appliedImageMemoryLimit != selected {
            await graph.budget.setMaximumBytes(selected.bytes)
            appliedImageMemoryLimit = selected
            logger?.log(["phase": "image-memory-limit", "event": "applied", "maximumMiB": String(selected.rawValue)])
        }
        guard state.imageMemoryLimit == selected, eligibleForWork else { return }
        if selected.rawValue > handledImageMemoryLimit.rawValue {
            guard advancedWork == nil, await graph.budget.snapshot().images == 0 else { return }
            guard state.imageMemoryLimit == selected, eligibleForWork, advancedWork == nil else { return }
            do {
                let count = try await store.retryIndexReadLimits(now: now())
                logger?.log(["phase": "image-memory-limit", "event": "retry-rearmed", "items": String(count)])
            } catch {
                state.message = imageMemoryFailureSummary; state.messageDetail = error.localizedDescription
                return
            }
        }
        guard state.imageMemoryLimit == selected else { return }
        // Marker follows successful rearm and precedes new work, so a new failure
        // at this limit is not retried again on every launch or UI refresh.
        if handledImageMemoryLimit != selected {
            handledImageMemoryLimit = selected
            imageMemoryPreferences?.set(selected.rawValue, forKey: ImageMemoryLimit.handledKey)
        }
        if state.message == imageMemoryFailureSummary { state.message = nil; state.messageDetail = nil }
    }

    func bootstrap() async {
        guard !started, !stopped else { return }
        started = true
        if logger == nil {
            do {
                let logger = try RunLogger(directory: logsURL, onFailure: { [weak self] message in
                    Task { await self?.logFailed(message) }
                })
                self.logger = logger
            } catch {
                // Logging is intentionally non-blocking: continue opening the store and syncing.
                logFailed(error.localizedDescription)
            }
        }
        do {
            store = try SyncStore(url: databaseURL, readExecutor: executor)
        } catch {
            setBootstrapFailure(summary: "无法打开本地同步数据库，同步尚未启动。", error: error)
            return
        }
        do {
            try await refreshSources()
        } catch {
            setBootstrapFailure(summary: "无法读取来源配置，同步尚未启动。", error: error)
            return
        }
        bootstrapRetryAt = nil
        state.message = nil; state.messageDetail = nil
        state.snapshot.summaryError = nil; state.snapshot.storageRetryPending = false
        if validatesBundledConfiguration {
            do {
                let root = try DedupConfiguration.bundledResourceDirectory()
                let configuration = try await configurationLoader(root)
                // Freeze the validated records once per process, even with no enabled
                // source. Only expensive model/gateway construction waits for eligibility.
                guard let store else { throw AdvancedDedupError.invalidConfiguration }
                try await store.rebindEquivalentSourceFingerprints(to: configuration.fingerprint)
                let authorization = authorized
                if advancedFactory == nil {
                    advancedFactory = bootstrapFactory ?? { store, executor, directory, now, logger in
                        try await AdvancedRuntimeGraph.load(store: store, executor: executor, directory: directory,
                            now: now, resourceDirectory: root, configuration: configuration, logger: logger, authorized: authorization)
                    }
                }
            } catch {
                if case .busy = error as? SyncStoreError {
                    setBootstrapFailure(summary: "无法准备本地同步数据库，同步尚未启动。", error: error)
                } else { advancedLoadFailed(error) }
                return
            }
        }
        await tick(force: true)
    }

    private func logFailed(_ message: String) {
        loggingWarning = "日志文件写入失败，同步仍在继续，但排查信息可能不完整。"
        loggingWarningDetail = message
    }

    private func setBootstrapFailure(summary: String, error: Error) {
        if case .busy = error as? SyncStoreError {
            started = false; bootstrapRetryAt = now().addingTimeInterval(5)
            if !state.snapshot.storageRetryPending { logger?.log(["phase":"bootstrap", "event":"database-lock-wait"]) }
            state.snapshot.storageRetryPending = true; state.snapshot.summaryError = error.localizedDescription
            state.message = nil; state.messageDetail = nil
            return
        }
        bootstrapRetryAt = nil; state.snapshot.storageRetryPending = false
        state.message = summary
        state.messageDetail = error.localizedDescription
    }

    func current() async -> RuntimeState {
        refreshAuthorization()
        if let engine { state.acceptEngineSnapshot(await engine.snapshot()) }
        else if let store {
            do {
                state.snapshot.summary = try await store.activeSourceSummary()
                state.snapshot.summaryError = nil
                state.snapshot.storageRetryPending = false
            } catch {
                state.snapshot.summaryError = error.localizedDescription
                if case .busy = error as? SyncStoreError { state.snapshot.storageRetryPending = true }
                else { state.snapshot.storageRetryPending = false }
            }
        }
        // A successful statistics read does not complete deferred initialization.
        if bootstrapRetryAt != nil { state.snapshot.storageRetryPending = true }
        if let graph = advancedGraph {
            // UI polling publishes aggregates at the profile cadence; transitions are also
            // published when an owned batch ends. No per-representation main-actor traffic.
            let producerActivity: IndexActivity = state.sources.contains(where: \.enabled) ? await graph.coordinator.activity(now: now()) : .idle
            let activity: IndexActivity = !eligibleForWork && producerActivity != .idle && producerActivity != .maintaining ? .waiting : producerActivity
            if nextProgressAt == nil || now() >= nextProgressAt! || activity != publishedIndexActivity {
                publishedProgress = await graph.coordinator.progress()
                nextProgressAt = now().addingTimeInterval(graph.configuration.resources.progressPublishIntervalSeconds)
            }
            state.snapshot.indexProgress = state.sources.contains(where: \.enabled) ? publishedProgress : nil
            state.snapshot.indexActivity = activity
            publishedIndexActivity = activity
        }
        await publishLivePhotoProgress()
        state.nextScan = schedule.nextScanAt
        var result = state
        result.warning = loggingWarning
        result.warningDetail = loggingWarningDetail
        return result
    }

    /// Losing the Photos permission needs a person, so it is announced on the transition instead
    /// of every poll. The first read only records the state; launch is not a revocation.
    private func refreshAuthorization() {
        let granted = authorized()
        if let previous = lastKnownAuthorization, previous != granted {
            // Permission transitions can hide Photos changes. Resume must reconcile
            // immediately even when the ordinary 30-minute deadline is still future.
            advancedGraph?.photos.invalidateObservationContinuity()
            changePending = true
            nextProgressAt = nil
        }
        if let previous = lastKnownAuthorization, previous, !granted {
            postNotification(title: "PhotosYNC 需要处理",
                             body: "失去“照片”读写权限，同步已暂停。请在设置中重新授权。")
        }
        lastKnownAuthorization = granted
        state.authorized = granted
        updateModelEligibility()
    }

    private func postNotification(title: String, body: String) {
        guard notificationsEnabled() else { return }
        if let notification { notification(title, body); return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    func requestAuthorization() async {
        _ = await requestAuthorizationAction()
        await tick(force: true)
    }

    func add(_ url: URL) async throws {
        guard let store else { throw CocoaError(.fileReadUnknown) }
        if let engine { _ = try await engine.addSource(url: url) }
        else { _ = try await store.registerSource(url: url) }
        try await refreshSources()
        await tick(force: true)
    }

    func enable(_ id: UUID) async throws {
        guard let store else { throw CocoaError(.fileReadUnknown) }
        // Visible sources exclude removed configurations. Reuse registration so path validation,
        // source identity, and successful history follow the same rules as adding a directory.
        guard let source = try await store.sources().first(where: { $0.id == id }) else {
            throw RuntimeSourceOperationError.sourceRemoved
        }
        try await add(source.url)
    }

    func disable(_ id: UUID) async throws {
        if let engine { try await engine.disableSource(id: id) }
        else { try await store?.disableSource(id: id) }
        schedule.recordSourceRecovered(id)
        registeredFailures.remove(id)
        try await refreshSources()
        await applyAnalysisEligibility()
    }

    func removeSource(_ id: UUID) async throws {
        guard let store else { throw CocoaError(.fileReadUnknown) }
        if let engine { try await engine.removeSource(id: id) }
        else { try await store.removeSource(id: id) }
        schedule.recordSourceRecovered(id)
        registeredFailures.remove(id)
        state.snapshot.sourcePhases.removeValue(forKey: id)
        state.snapshot.waitingSources.removeValue(forKey: id)
        state.snapshot.sourceIssueDetails.removeValue(forKey: id)
        try await refreshSources()
        await applyAnalysisEligibility()
    }

    private func refreshSources() async throws {
        state.sources = try await store?.sources() ?? []
    }

    func pause() async {
        schedule.pause()
        modelRecovery?.cancel()
        state.snapshot.isPaused = true
        updateModelEligibility()
        await livePhotoCompletion?.setPaused(true)
        await livePhotoInventory?.setPaused(true)
        await engine?.pause()
        await applyAnalysisEligibility()
        await advancedGraph?.coordinator.setPaused(true)
        if let graph = advancedGraph { publishedProgress = await graph.coordinator.progress() }
    }

    func resume() async {
        guard !stopped else { return }
        // Resume clears engine pause without dispatching a second competing scan.
        state.snapshot.isPaused = false
        await engine?.setPaused(false)
        await applyAnalysisEligibility()
        if schedule.resume(now: now()) { schedule.finished(now: now()) }
        await tick(force: true, retryModel: true)
    }

    func stop() async {
        stopped = true
        updateModelEligibility()
        changeObserver?.cancel(); changeObserver = nil
        schedule.pause()
        await livePhotoCompletion?.setPaused(true)
        await livePhotoInventory?.setPaused(true)
        await engine?.pause()
        await advancedGraph?.coordinator.setPaused(true)
        // Do not cancel physical Photos submission: the engine persists its callback.
    }

    func tick(force: Bool = false, includeAdvanced: Bool = true, retryModel: Bool = false, retryLivePhoto: Bool = false, retryIndexReadLimits: Bool = false) async {
        guard !stopped else { return }
        refreshAuthorization()
        if let retry = bootstrapRetryAt {
            if !state.snapshot.isPaused, state.authorized, force || now() >= retry { await bootstrap() }
            return
        }
        await applyAnalysisEligibility()
        guard eligibleForWork else { return }
        if retryLivePhoto { manualLivePhotoRetryPending = true; nextLivePhotoWorkAt = nil }
        if retryIndexReadLimits { manualIndexReadRetryPending = true }
        if retryModel { manualModelRetryPending = true }
        await applyImageMemoryLimitIfReady()
        guard eligibleForWork else { return }
        if engine == nil { startAdvancedGraphIfNeeded(); return }
        if let engine, await engine.recoverStorageIfPossible() {
            pendingAdvancedScan = true
            if state.message == dueRetryQueryFailureSummary {
                state.message = nil; state.messageDetail = nil
            }
        }
        if eligibleForImageWork, let model = advancedGraph?.model as? any ModelExecutionRecovering {
            // Coalesce ticks while the single physical queue is loading/validating.
            guard modelRecovery == nil else { return }
            let retry = manualModelRetryPending
            manualModelRetryPending = false
            let recovery = Task { try await model.prepareExecution(forceRetry: retry) }
            modelRecovery = recovery
            var failure: Error?
            do { try await recovery.value } catch { failure = error }
            modelRecovery = nil
            modelPreparationDeferred = failure != nil
            refreshAuthorization()
            if let failure, !(failure is ModelExecutionUnavailable) && !(failure is CancellationError) {
                advancedLoadFailed(failure); return
            }
            if manualModelRetryPending && eligibleForWork {
                await tick(force: true); return
            }
            guard failure == nil, eligibleForWork else {
                if livePhotoInventory != nil && eligibleForWork { scheduleAdvancedWork(force: force) }
                return
            }
        }
        guard let engine else { return }
        if manualIndexReadRetryPending, eligibleForImageWork, imageMemoryLimitIsCurrent, let graph = advancedGraph {
            manualIndexReadRetryPending = false
            do { try await graph.coordinator.retryReadLimits(now: now()) }
            catch { state.message = "无法重新尝试图库分析，请稍后重试。"; state.messageDetail = error.localizedDescription; return }
            guard eligibleForWork else { return }
        }
        if includeAdvanced { scheduleAdvancedWork(force: force) }
        scheduleLivePhotoWork()
        let explicitForce = force
        let force = force || pendingAdvancedScan
        let now = now()
        if round != nil {
            // Observe periodic ticks even while busy so their cadence is advanced and dropped.
            if !force { _ = schedule.request(now: now) }
            return
        }
        let enabled = Set(state.sources.filter(\.enabled).map(\.id))
        let ids: [UUID]
        if force {
            guard schedule.requestNow(now: now) else { return }
            // Index readiness reopens healthy work, but is not a manual request to
            // bypass an unavailable source's recovery deadline.
            let due = Set(schedule.dueRecoverySources(now: now)).intersection(enabled)
            let unavailableRoots = Set(state.sources.compactMap { source -> UUID? in
                let rootIssue = state.snapshot.sourceIssueDetails[source.id]?.contains {
                    $0.kind == .sourceAvailability && $0.path == source.url.path
                } == true
                return rootIssue ? source.id : nil
            })
            ids = explicitForce ? Array(enabled)
                : Array(enabled.subtracting(registeredFailures.intersection(unavailableRoots)).union(due))
        } else if schedule.request(now: now) {
            let due = Set(schedule.dueRecoverySources(now: now)).intersection(enabled)
            ids = Array(enabled.subtracting(registeredFailures).union(due))
        } else {
            guard let store else { return }
            let dueFiles: Set<UUID>
            do {
                dueFiles = Set(try await store.dueRetrySourceIDs(at: now))
                if state.message == dueRetryQueryFailureSummary {
                    state.message = nil
                    state.messageDetail = nil
                }
            } catch {
                guard !stopped else { return }
                if case .busy = error as? SyncStoreError {
                    // Publish the engine's recoverable wait instead of a second,
                    // user-action error which could outlive the lock itself.
                    state.acceptEngineSnapshot(await engine.snapshot())
                    if state.message == dueRetryQueryFailureSummary {
                        state.message = nil; state.messageDetail = nil
                    }
                    return
                }
                state.message = dueRetryQueryFailureSummary
                state.messageDetail = error.localizedDescription
                return
            }

            // The store query suspends this actor. Permission, pause, source configuration, and
            // an existing round can all change while it is in flight, so do not reuse the earlier
            // admission decision.
            refreshAuthorization()
            guard !stopped, state.authorized, !state.snapshot.isPaused, round == nil else { return }
            let refreshedEnabled = Set(state.sources.filter(\.enabled).map(\.id))
            guard !refreshedEnabled.isEmpty else { return }
            let dueSourceRecovery = Set(schedule.dueRecoverySources(now: now)).intersection(refreshedEnabled)
            let heldSources = registeredFailures.union(state.snapshot.deferredSources)
            let eligibleFiles = dueFiles.intersection(refreshedEnabled).subtracting(heldSources)
                .union(dueFiles.intersection(dueSourceRecovery))

            if !eligibleFiles.isEmpty {
                // File retry deadlines are independent from the 60-second source-recovery poll.
                guard schedule.requestNow(now: now) else { return }
                ids = Array(eligibleFiles.union(dueSourceRecovery))
            } else if (!dueSourceRecovery.isEmpty || state.snapshot.blockingError != nil), schedule.requestRecovery(now: now) {
                ids = state.snapshot.blockingError != nil
                    ? Array(refreshedEnabled.subtracting(registeredFailures).union(dueSourceRecovery))
                    : Array(dueSourceRecovery)
            } else {
                return
            }
        }
        pendingAdvancedScan = false
        round = Task {
            await engine.scan(sourceIDs: ids)
            await self.finishedRound(ids: ids, snapshot: await engine.snapshot())
        }
    }

    private func finishedRound(ids: [UUID], snapshot: EngineSnapshot) async {
        state.acceptEngineSnapshot(snapshot)
        let enabled = Set(state.sources.filter(\.enabled).map(\.id))
        // Count failures once per attempted round, never once per UI polling tick.
        for id in ids where enabled.contains(id) {
            let sourceUnavailable = snapshot.waitingSources[id]?.isSourceAvailability == true
            let deferred = snapshot.deferredSources.contains(id)
            if sourceUnavailable {
                schedule.recordSourceFailure(id, now: now())
                registeredFailures.insert(id)
            } else {
                // File and submission issues do not quarantine a healthy source.
                schedule.recordSourceFailureRecovered(id)
                registeredFailures.remove(id)
            }
            if deferred {
                // Normal waiting: come back shortly without recording a failure or showing one.
                schedule.recordSourceDeferral(id, now: now())
            } else {
                schedule.recordSourceDeferralRecovered(id)
            }
        }
        schedule.finished(now: now())
        round = nil
        // Pre-scan admission may have rejected a reserved pair while its directory
        // was still enumerating. Preserve this wake even if another LP slice owns work.
        if !ids.isEmpty {
            livePhotoSourceReadyPending = true
            scheduleLivePhotoWork()
        }
        if pendingAdvancedScan { await tick(includeAdvanced: false) }
    }

    private var eligibleForWork: Bool {
        !stopped && state.authorized && !state.snapshot.isPaused
    }

    private var eligibleForImageWork: Bool { eligibleForWork && state.sources.contains(where: \.enabled) }
    private func updateModelEligibility() {
        let eligible = eligibleForImageWork
        (advancedGraph?.model as? any ModelExecutionRecovering)?.setExecutionEligible(eligible)
        if !eligible {
            manualModelRetryPending = false; modelRecovery?.cancel()
            if !eligibleForWork || lastImageEligibility == true { loading?.cancel() }
        }
        lastImageEligibility = eligible
    }

    private func applyAnalysisEligibility() async {
        updateModelEligibility()
        await livePhotoInventory?.setPaused(!eligibleForWork)
        await livePhotoCompletion?.setPaused(!eligibleForWork)
        guard let graph = advancedGraph else { return }
        await graph.coordinator.setPaused(!eligibleForWork)
        await graph.service.setPaused(!eligibleForImageWork)
    }

    private func startAdvancedGraphIfNeeded() {
        guard loading == nil, let store, let advancedFactory else { return }
        // A hard resource failure remains one-shot. Ordinary scan urgency never grants
        // the separate user-authorized exception to the model loading deadline.
        guard !advancedLoadAttempted || modelRetryAt != nil else { return }
        if let modelRetryAt, !manualModelRetryPending, now() < modelRetryAt { return }
        manualModelRetryPending = false
        modelRetryAt = now().addingTimeInterval(60)
        advancedLoadAttempted = true
        state.snapshot.indexActivity = .queued
        state.snapshot.indexProgress = IndexProgress(state: .preparing, totalsKnown: false, totalAssets: 0,
            readyAssets: 0, totalRepresentations: 0, readyRepresentations: 0, excludedAssets: 0, issue: nil)
        let executor = self.executor, now = self.now
        let directory: SyncEngine.DirectoryFactory = injectedDirectory ?? { DirectoryReader(sourceID: $0, executor: executor) }
        loading = Task { [weak self] in
            do {
                let graph = try await advancedFactory(store, executor, directory, now, self?.logger)
                await self?.install(graph, store: store, directory: directory)
            } catch is CancellationError { await self?.advancedLoadCancelled() }
            catch { await self?.advancedLoadFailed(error) }
        }
    }

    private func advancedLoadCancelled() async {
        loading = nil; advancedLoadAttempted = false
        state.snapshot.indexActivity = .waiting
        state.message = nil; state.messageDetail = nil
        state.snapshot.indexProgress = IndexProgress(state: state.snapshot.isPaused ? .paused : .waiting,
            totalsKnown: false, totalAssets: 0, readyAssets: 0, totalRepresentations: 0,
            readyRepresentations: 0, excludedAssets: 0, issue: nil)
        refreshAuthorization()
        if manualModelRetryPending && eligibleForWork { await tick(force: true) }
    }

    private func advancedLoadFailed(_ error: Error) {
        loading = nil
        state.snapshot.indexActivity = .waiting
        if error is ModelExecutionUnavailable {
            modelRetryAt = now().addingTimeInterval(60)
            state.message = nil; state.messageDetail = nil
            state.snapshot.indexProgress = IndexProgress(state: .waiting, totalsKnown: false, totalAssets: 0,
                readyAssets: 0, totalRepresentations: 0, readyRepresentations: 0, excludedAssets: 0,
                issue: ModelExecutionUnavailable.summary)
            logger?.log(["phase": "advanced-initialization", "result": "model-waiting", "error": String(describing: error)])
            return
        }
        modelRetryAt = nil
        state.message = "照片判重配置不可用，同步尚未启动。"
        state.messageDetail = error.localizedDescription
        state.snapshot.indexProgress = IndexProgress(state: .waiting, totalsKnown: false, totalAssets: 0,
            readyAssets: 0, totalRepresentations: 0, readyRepresentations: 0, excludedAssets: 0,
            issue: "照片判重配置不可用，请检查应用资源。")
        logger?.log(["phase": "advanced-initialization", "result": "unavailable", "error": String(describing: error)])
    }

    private func install(_ graph: AdvancedRuntimeGraph, store: SyncStore, directory: @escaping SyncEngine.DirectoryFactory) async {
        advancedGraph = graph
        (graph.model as? any ModelExecutionRecovering)?.setExecutionAuthorization(authorized)
        updateModelEligibility()
        modelRetryAt = nil; state.message = nil; state.messageDetail = nil
        let executor = self.executor
        let engineReference = LivePhotoEngineReference()
        if let photos = graph.photos as? any LivePhotoPhotosGateway {
            livePhotoInventory = LivePhotoInventoryCoordinator(store: store, photos: photos, metadata: livePhotoMetadata, wallNow: now, diagnostics: graph.diagnostics)
            livePhotoCompletion = LivePhotoCoordinator(store: store, photos: photos, metadata: livePhotoMetadata, executor: executor, wallNow: now, diagnostics: graph.diagnostics,
                sourceAdmission: { engineReference.allows($0) })
            await livePhotoInventory?.setPaused(!eligibleForWork)
            await livePhotoCompletion?.setPaused(!eligibleForWork)
            do {
                if eligibleForWork {
                    _ = try await livePhotoInventory?.prepareContext()
                    try await livePhotoCompletion?.recover(); livePhotoRecoveryReady = true
                }
            } catch {
                livePhotoIssue = SourceIssue(summary: "正在核实历史 Live Photo 提交结果。", detail: error.localizedDescription, kind: .submission)
            }
        }
        engine = SyncEngine(store: store, photos: graph.photos, directory: directory,
            metadata: { MetadataReader(sourceID: $0, executor: executor) },
            livePhotoDirectoryObserver: livePhotoCompletion,
            livePhotoMetadata: { LivePhotoMetadataReader(sourceID: $0, executor: executor) }, logger: logger,
            advancedDedup: graph.service, indexCoordinator: graph.coordinator, requiresAdvancedDedup: true,
            dedupConfiguration: graph.configuration, legacySkipReevaluation: graph.legacy,
            notifyIssue: { [weak self] summary in
                Task { await self?.postNotification(title: "PhotosYNC 需要处理", body: summary) }
            }, notifySourceIssue: { [weak self] _, recovered, issue in
                Task { await self?.postNotification(title: recovered ? "PhotosYNC 来源已恢复" : "PhotosYNC 来源等待恢复",
                    body: recovered ? "来源已恢复正常同步。" : (issue?.summary ?? "来源暂时不可用，将自动重试。恢复后不再提示。")) }
            }, now: now)
        engineReference.set(engine)
        await engine?.setPaused(state.snapshot.isPaused || stopped)
        refreshAuthorization()
        await applyAnalysisEligibility()
        if !stopped {
            let events = graph.photos.changes()
            changeObserver = Task { [weak self] in
                for await event in events {
                    guard !Task.isCancelled else { break }
                    await self?.libraryChanged(event)
                }
            }
        }
        loading = nil
        await tick(force: true)
    }

    func libraryChanged(_ event: PhotosIndexChange) async {
        indexEventPending = true
        let receipt = await advancedGraph?.coordinator.libraryChanged(event)
        let name: String, count: Int?
        switch event {
        case .incremental(let delta): name = "incremental"; count = delta.changedAssetIDs.count + delta.deletedAssetIDs.count
        case .fullReconcileRequired: name = "fullReconcileRequired"; count = nil
        case .contextInvalidated: name = "contextInvalidated"; count = nil
        }
        if event == .fullReconcileRequired || event == .contextInvalidated {
            if let receipt { pendingFullChangeSerial = max(pendingFullChangeSerial ?? receipt, receipt) }
            else { changePending = true }
        }
        var fields = ["phase": "index-trigger", "trigger": "photos-event", "event": name, "unit": "eventAssetIDs"]
        fields["count"] = count.map(String.init)
        logger?.log(fields)
        // The coordinator may finish a pass while this handler awaits its receipt.
        await consumeCoveredFullChange()
        await tick()
    }

    private func consumeCoveredFullChange() async {
        guard let receipt = pendingFullChangeSerial, let graph = advancedGraph else { return }
        let covered = await graph.coordinator.reconciliationCovers(change: receipt)
        // A newer event or forced request may arrive while the actor query waits.
        // Only the captured event receipt is consumed; force and wake flags survive.
        if covered && pendingFullChangeSerial == receipt { pendingFullChangeSerial = nil }
    }

    private func scheduleAdvancedWork(force: Bool) {
        guard let graph = advancedGraph else { return }
        if force { changePending = true }
        let reason = changePending ? "forced" : pendingFullChangeSerial != nil ? "photos-change" : "periodic"
        let reconcile = schedule.requestPhotosReconciliation(now: now(), force: changePending || pendingFullChangeSerial != nil)
        guard advancedWork == nil else {
            // A due-work-only batch can be busy when a periodic reconcile becomes due.
            // Release a newly acquired schedule gate; explicit changes remain coalesced.
            if reconcile { schedule.finishedPhotosReconciliation() }
            return
        }
        if reconcile { changePending = false; pendingFullChangeSerial = nil }
        indexEventPending = false
        advancedWork = Task { await self.runAdvancedWork(graph, reconcile: reconcile, reconciliationReason: reason) }
    }

    private func scheduleLivePhotoWork() {
        guard eligibleForWork, livePhotoWorkTask == nil, livePhotoInventory != nil,
              nextLivePhotoWorkAt == nil || now() >= nextLivePhotoWorkAt! else { return }
        livePhotoSourceReadyPending = false
        livePhotoWorkTask = Task { await self.runLivePhotoWork() }
    }
    private func runLivePhotoWork() async {
        let sliceStarted = ProcessInfo.processInfo.systemUptime
        var continueImmediately = false
        var exitReason = "ineligible"
        var inventoryItems = 0, completionAdvances = 0
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - sliceStarted
            if inventoryItems > 0 || completionAdvances > 0 {
                advancedGraph?.diagnostics.recordTiming(stage: "live_photo_worker_slice_wall", seconds: elapsed)
            }
            advancedGraph?.diagnostics.state("live-photo-worker", value: exitReason, fields: [
                "inventoryItems": String(inventoryItems), "completionAdvances": String(completionAdvances),
                "elapsedMS": String(elapsed * 1000)])
            livePhotoWorkTask = nil
            if continueImmediately || livePhotoSourceReadyPending { scheduleLivePhotoWork() }
        }
        guard eligibleForWork, let inventory = livePhotoInventory, let completion = livePhotoCompletion,
              let photos = advancedGraph?.photos as? any LivePhotoPhotosGateway else { return }
        do {
            // Bound each slice and yield between items. Only proven progress schedules
            // a successor; waiting/no-progress still uses the normal wake/retry path.
            for index in 0..<16 {
                refreshAuthorization()
                guard eligibleForWork else { exitReason = "ineligible"; break }
                let admission = await photos.livePhotoReadAdmission()
                guard eligibleForWork else { exitReason = "ineligible"; break }
                guard admission == .available else { exitReason = "reader-unavailable"; break }
                let summary = try await inventory.summary()
                guard eligibleForWork else { exitReason = "ineligible"; break }
                guard summary.phase != .enumerating else { exitReason = "enumerating"; break }
                if !livePhotoRecoveryReady { try await completion.recover(); livePhotoRecoveryReady = true }
                guard eligibleForWork else { exitReason = "ineligible"; break }
                if manualLivePhotoRetryPending {
                    manualLivePhotoRetryPending = false
                    try await inventory.retryAttention(now: now())
                    try await completion.retryAttention(now: now())
                }
                let inventoryActivity = await inventory.activity(now: now())
                guard eligibleForWork else { exitReason = "ineligible"; break }
                let itemStarted = ProcessInfo.processInfo.systemUptime
                let inventoried = inventoryActivity == .queued(.identification) ? try await inventory.processNextInventoryItem(now: now()) : false
                if inventoried {
                    inventoryItems += 1
                    advancedGraph?.diagnostics.recordTiming(stage: "live_photo_inventory_item_wall", seconds: ProcessInfo.processInfo.systemUptime - itemStarted)
                }
                refreshAuthorization()
                guard eligibleForWork else { exitReason = "ineligible"; break }
                let completionDue = try await completion.hasDueWork(now: now())
                guard eligibleForWork else { exitReason = "ineligible"; break }
                var advanced = false
                if inventoried || completionDue {
                    let started = ProcessInfo.processInfo.systemUptime
                    advanced = try await completion.advanceNext(now: now(), refreshDiscovery: inventoried)
                    if advanced {
                        completionAdvances += 1
                        advancedGraph?.diagnostics.recordTiming(stage: "live_photo_completion_advance_wall", seconds: ProcessInfo.processInfo.systemUptime - started)
                    }
                }
                livePhotoIssue = nil; livePhotoDeferrals = 0; nextLivePhotoWorkAt = nil; livePhotoFailureRetry = false
                guard inventoried || advanced else { exitReason = "no-progress"; break }
                let uptime = ProcessInfo.processInfo.systemUptime
                if uptime >= nextWorkerProgressUptime {
                    nextWorkerProgressUptime = uptime + (advancedGraph?.configuration.resources.progressPublishIntervalSeconds ?? 1)
                    await publishLivePhotoProgress()
                }
                await Task.yield()
                if index == 15 { continueImmediately = true; exitReason = "slice-limit" }
            }
        } catch is CancellationError { exitReason = "cancelled" }
        catch let deferred as LivePhotoReadDeferred {
            livePhotoIssue = nil; nextLivePhotoWorkAt = nil
            exitReason = deferred == .resourceChanged ? "resource-changed" : "classification-deferred"
        }
        catch let error as ReadExecutorError {
            deferLivePhotoWork(); livePhotoFailureRetry = error == .timedOut; exitReason = "read-deferred"
        }
        catch LivePhotoResourceReadError.budgetBusy { deferLivePhotoWork(); exitReason = "budget-busy" }
        catch is PhotosAdmissionDeferred { deferLivePhotoWork(); exitReason = "admission-deferred" }
        catch LivePhotoResourceReadError.resourceLimit { livePhotoIssue = nil; nextLivePhotoWorkAt = nil; exitReason = "resource-limit" }
        catch LivePhotoResourceReadError.workingSetLimit { livePhotoIssue = nil; nextLivePhotoWorkAt = nil; exitReason = "resource-limit" }
        catch {
            exitReason = "retry-wait"
            nextLivePhotoWorkAt = now().addingTimeInterval(60)
            livePhotoFailureRetry = true
            livePhotoIssue = SourceIssue(summary: "部分 Live Photo 暂时无法处理，稍后自动重试。", detail: error.localizedDescription, kind: .file)
            logger?.log(["phase": "live-photo-work", "result": "waiting", "error": String(describing: error)])
        }
        if !continueImmediately { await publishLivePhotoProgress() }
    }
    private func deferLivePhotoWork() {
        livePhotoFailureRetry = false
        livePhotoDeferrals += 1
        nextLivePhotoWorkAt = now().addingTimeInterval(sourceDeferralDelay(count: livePhotoDeferrals))
    }
    private func publishLivePhotoProgress() async {
        livePhotoProgressGeneration &+= 1
        let generation = livePhotoProgressGeneration
        var inventorySummary = state.snapshot.livePhotoInventory
        var completionSummary = state.snapshot.livePhotoWork
        var progressIssue: SourceIssue?
        do {
            inventorySummary = try await livePhotoInventory?.summary()
            completionSummary = try await livePhotoCompletion?.summary() ?? LivePhotoWorkSummary()
        } catch {
            progressIssue = SourceIssue(summary: "无法读取 Live Photo 处理进度，稍后继续。", detail: error.localizedDescription, kind: .file)
        }
        // These awaits may reenter current()/other publishers. Never assemble a
        // partial array in shared state or append to another invocation's result.
        var activities = [LivePhotoActivity]()
        if let inventory = livePhotoInventory { activities.append(await inventory.activity(now: now(), summary: inventorySummary)) }
        if let completion = livePhotoCompletion { activities.append(await completion.activity(now: now(), summary: completionSummary)) }
        if !eligibleForWork || (livePhotoFailureRetry && nextLivePhotoWorkAt.map({ $0 > now() }) == true) {
            activities = activities.map {
                if case .queued = $0 { return .waiting(nextRetryAt: nextLivePhotoWorkAt) }; return $0
            }
        }
        // Only a completed newer publication supersedes this one. A newer call
        // still awaiting its data cannot leave the older caller without a result.
        guard generation > committedLivePhotoProgressGeneration else { return }
        committedLivePhotoProgressGeneration = generation
        state.snapshot.livePhotoInventory = inventorySummary
        state.snapshot.livePhotoWork = completionSummary
        state.snapshot.livePhotoActivities = activities
        state.snapshot.livePhotoIssue = progressIssue ?? livePhotoIssue ?? completionSummary.issue
        let visible = state.snapshot.hasLivePhotoWork || activities.contains { $0 != .idle }
        let phase = activities.contains(.working(.completion)) || activities.contains(.queued(.completion)) ? "completion" :
            activities.contains(.working(.identification)) || activities.contains(.queued(.identification)) ? "identification" :
            activities.contains(.draining) ? "draining" : visible ? "waiting" : "idle"
        let attention = (inventorySummary?.requiresAttention ?? 0) + completionSummary.requiresAttentionGroups
        advancedGraph?.diagnostics.state("live-photo-task", value: "\(phase):paused=\(state.snapshot.isPaused):attention=\(attention > 0)", fields: [
            "visible": String(visible), "publication": String(generation),
            "identified": String(inventorySummary?.identified ?? 0), "skipped": String(inventorySummary?.skipped ?? 0),
            "processed": String(inventorySummary?.processed ?? 0), "pending": String(inventorySummary?.pending ?? 0),
            "unresolved": String(inventorySummary?.unresolved ?? 0), "requiresAttention": String(attention)])
    }

    private func runAdvancedWork(_ graph: AdvancedRuntimeGraph, reconcile: Bool, reconciliationReason: String) async {
        let previousReady = publishedProgress?.state == .ready
        let memoryLimitWasCurrent = imageMemoryLimitIsCurrent
        var reconciliationFailed = false
        if eligibleForWork {
            if reconcile {
                logger?.log(["phase": "index-trigger", "trigger": "runtime-reconcile", "reason": reconciliationReason])
                do {
                    if reconciliationReason == "periodic" { try await graph.coordinator.reconcileIfNeeded() }
                    else { try await graph.coordinator.reconcile() }
                }
                catch is CancellationError { reconciliationFailed = true }
                catch {
                    reconciliationFailed = true
                    logger?.log(["phase": "index-reconcile", "result": "waiting", "continuation": "next-wake", "error": String(describing: error)])
                }
            }
            // A memory change waits only for image analysis. Catalog and source
            // recovery keep progressing even if an old physical reader is stalled.
            if !reconciliationFailed, eligibleForImageWork, imageMemoryLimitIsCurrent,
               await graph.coordinator.hasDueWork(now: now()), eligibleForImageWork, imageMemoryLimitIsCurrent {
                await graph.coordinator.processDueWork(now: now())
            }
            // The gateway owns a single catalog session. Keep both enumerators here.
            if eligibleForWork {
                do {
                    if let inventory = livePhotoInventory, try await inventory.summary().phase == .enumerating {
                        try await inventory.resumeInitialInventory()
                    }
                }
                catch is CancellationError { }
                catch { livePhotoIssue = SourceIssue(summary: "图库分析暂时无法继续，稍后自动重试。", detail: error.localizedDescription, kind: .file) }
            }
            scheduleLivePhotoWork()
            if eligibleForWork, let engine {
                do {
                    let reopened = try await engine.processLegacySkips(limit: graph.configuration.resources.catalogBatchSize)
                    if reopened > 0 { pendingAdvancedScan = true }
                    if state.message == legacyFailureSummary { state.message = nil; state.messageDetail = nil }
                } catch is CancellationError {
                    // Cancellation never fabricates a file/source failure.
                } catch {
                    state.message = legacyFailureSummary; state.messageDetail = error.localizedDescription
                }
            }
        }
        await publishLivePhotoProgress()
        publishedProgress = await graph.coordinator.progress()
        state.snapshot.indexProgress = state.sources.contains(where: \.enabled) ? publishedProgress : nil
        nextProgressAt = now().addingTimeInterval(graph.configuration.resources.progressPublishIntervalSeconds)
        if let p = publishedProgress, p != loggedProgress {
            loggedProgress = p
            logger?.log(["phase": "index-progress", "state": p.state.rawValue, "unit": "representations",
                "ready": String(p.readyRepresentations), "total": p.totalsKnown ? String(p.totalRepresentations) : "unknown",
                "readErrors": String(p.readErrorRepresentations),
                "waiting": p.totalsKnown ? String(max(0, p.totalRepresentations - p.readyRepresentations - p.readErrorRepresentations)) : "unknown",
                "readyAssets": String(p.readyAssets), "totalAssets": p.totalsKnown ? String(p.totalAssets) : "unknown"])
        }
        if !previousReady && publishedProgress?.state == .ready { pendingAdvancedScan = true }
        await consumeCoveredFullChange()
        if reconcile { schedule.finishedPhotosReconciliation() }
        var memoryChangeCanResume = false
        if memoryLimitWasCurrent, state.imageMemoryLimit.rawValue > handledImageMemoryLimit.rawValue {
            memoryChangeCanResume = await graph.budget.snapshot().images == 0
        }
        advancedWork = nil
        // A change delivered while busy is coalesced into one fresh batch. Zero legacy
        // reopens never marks that durable queue complete; the next existing tick retries it.
        // Metadata-only drain passes do not schedule themselves again while waiting.
        if !reconciliationFailed && (memoryChangeCanResume || changePending || pendingFullChangeSerial != nil || indexEventPending) { await tick() }
        // A source request remains pending through model backoff, but cannot wake
        // its own unavailable prerequisite. The existing external tick/manual retry
        // retries the model; independent Live Photo slices still advance normally.
        else if !reconciliationFailed && pendingAdvancedScan && round == nil && !modelPreparationDeferred { await tick(includeAdvanced: false) }
    }
}

private final class LivePhotoEngineReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var engine: SyncEngine?
    func set(_ value: SyncEngine?) { lock.lock(); engine = value; lock.unlock() }
    func allows(_ file: SourceFile) -> Bool { lock.lock(); let current = engine; lock.unlock(); return current?.livePhotoSourceCanSubmit(file) ?? false }
}
