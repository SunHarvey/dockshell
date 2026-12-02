import Combine
import DockShellDomain
import Foundation

public enum SFTPTransferJobPhase: Sendable, Equatable {
    case queued, connecting, running, waitingConflict, pausing, paused, interrupted, cancelling
    case completed, skipped, cancelled, failed

    public var isFinished: Bool {
        switch self {
        case .completed, .skipped, .cancelled, .failed: true
        default: false
        }
    }
}

/// A queue snapshot contains endpoint metadata and typed results only. Neither
/// file contents nor authentication secrets are retained in presentation state.
public struct SFTPTransferJob: Identifiable, Sendable {
    public var id: UUID { request.id }
    public let request: SFTPTransferRequest
    public fileprivate(set) var phase: SFTPTransferJobPhase = .queued
    public fileprivate(set) var progress: SFTPTransferProgress?
    public fileprivate(set) var bytesPerSecond: Double?
    public var remainingSeconds: Double? {
        guard phase == .running, !request.isDirectory, let progress, progress.stage == .transferring,
              progress.bytes < progress.totalBytes, let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        return Double(progress.totalBytes - progress.bytes) / bytesPerSecond
    }
    public fileprivate(set) var failure: SFTPTransferFailure?
    public fileprivate(set) var connectionError: (any Error)?
    public fileprivate(set) var resolvedDestination: SFTPTransferLocation?
    fileprivate let profile: ServerProfile

    fileprivate var hasWarning: Bool {
        guard let failure else { return false }
        return !failure.residues.isEmpty || failure.uncertainDestination != nil
    }
}

/// Conflict forms share one visible slot. A queued decision can only be answered
/// from its own visible form, and cancelling its job never consumes another form.
@MainActor
private final class TransferConflictRendezvous {
    private struct Pending {
        let conflict: SFTPTransferConflict
        let continuation: CheckedContinuation<SFTPTransferDecision, any Error>
    }

    var onChange: ((SFTPTransferConflict?, UUID, Bool) -> Void)?
    private var active: Set<UUID> = []
    private var pending: [Pending] = []

    func begin(_ id: UUID) { active.insert(id) }

    func ask(_ conflict: SFTPTransferConflict, for id: UUID) async throws -> SFTPTransferDecision {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard active.contains(id), conflict.requestID == id,
                      !pending.contains(where: { $0.conflict.requestID == id }) else {
                    continuation.resume(throwing: SFTPTransferError.cancelled)
                    return
                }
                pending.append(Pending(conflict: conflict, continuation: continuation))
                onChange?(pending.first?.conflict, id, true)
                if Task.isCancelled { end(id) }
            }
        } onCancel: { [weak self] in Task { @MainActor in self?.cancelDecision(conflict) } }
    }

    private func cancelDecision(_ conflict: SFTPTransferConflict) {
        guard pending.contains(where: { $0.conflict.id == conflict.id }) else { return }
        end(conflict.requestID)
    }

    func answer(id: UUID, decision: SFTPTransferDecision) {
        guard let first = pending.first, first.conflict.id == id else { return }
        if case .replace = decision, !first.conflict.canReplace { return }
        pending.removeFirst()
        onChange?(pending.first?.conflict, first.conflict.requestID, false)
        first.continuation.resume(returning: decision)
    }

    func end(_ id: UUID) {
        active.remove(id)
        guard let index = pending.firstIndex(where: { $0.conflict.requestID == id }) else { return }
        let removed = pending.remove(at: index)
        onChange?(pending.first?.conflict, id, false)
        removed.continuation.resume(throwing: SFTPTransferError.cancelled)
    }
}

/// The queue admits one job during authentication. After that, every admitted job
/// shares the negotiated client. Retirement owns any client returned by a late login.
@MainActor
private final class TransferConnectionOwner {
    private let factory: any SFTPClientFactory
    private let prompts: SSHConnectionPrompts
    private(set) var client: (any SFTPClient)?
    private(set) var profile: ServerProfile?
    private(set) var handleLimit = 1
    private var connecting: Task<any SFTPClient, any Error>?
    private var generation = UUID()
    private var retirement: Task<Void, Never>?

    init(factory: any SFTPClientFactory, prompts: SSHConnectionPrompts) {
        self.factory = factory
        self.prompts = prompts
    }

    func connect(to profile: ServerProfile) async throws -> any SFTPClient {
        let token = generation, factory = factory
        let task = connecting ?? Task { try await factory.connect(to: profile) }
        retirement = nil
        connecting = task
        defer { if token == generation { connecting = nil } }
        let client = try await task.value
        let limit = await client.capabilities.maximumOpenHandles
        guard generation == token else { throw CancellationError() }
        self.client = client
        self.profile = profile
        handleLimit = max(1, limit)
        return client
    }

    func retire() -> Task<Void, Never> {
        if let retirement { return retirement }
        generation = UUID()
        let client = client, connecting = connecting
        self.client = nil; self.profile = nil; self.connecting = nil
        connecting?.cancel()
        prompts.cancelAll()
        let cleanup = Task {
            await client?.shutdown()
            if let late = try? await connecting?.value { await late.shutdown() }
        }
        retirement = cleanup
        return cleanup
    }
}

/// Chunk completions stay off the main actor. The queue samples the latest bytes
/// on its own clock so a stalled peer eventually shows zero speed and no ETA.
private actor TransferProgressMeter {
    private(set) var latest: SFTPTransferProgress?
    private var samples: [(ContinuousClock.Instant, UInt64)] = []

    func record(_ value: SFTPTransferProgress) {
        if samples.isEmpty { samples.append((.now, value.bytes)) }
        latest = value
    }

    func sample() -> (SFTPTransferProgress, Double?)? {
        guard let latest else { return nil }
        let now = ContinuousClock.now
        samples.append((now, latest.bytes))
        while samples.count > 2 && samples[1].0.duration(to: now) >= .seconds(3) {
            samples.removeFirst()
        }
        let (start, bytes) = samples[0]
        let elapsed = start.duration(to: now)
        guard elapsed >= .milliseconds(750), latest.bytes >= bytes, latest.stage == .transferring else {
            return (latest, nil)
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return (latest, Double(latest.bytes - bytes) / seconds)
    }
}

@MainActor
private final class RunningTransfer {
    let cancellation = SFTPTransferCancellation()
    let meter = TransferProgressMeter()
    var worker: Task<Void, Never>?
    var sampler: Task<Void, Never>?
    var stopDeadline: ContinuousClock.Instant?
    var cancelling = false
    var waitingForCleanupSlot = false
}

/// Admission across windows and tabs. Folder engines can run three children.
@MainActor
private final class WorkspaceTransferSlots {
    static let shared = WorkspaceTransferSlots()
    private struct Waiter {
        weak var queue: SFTPTransfersViewModel?
        let cost: Int
    }
    private var available = 6
    private var waiting: [Waiter] = []
    private weak var next: SFTPTransfersViewModel?

    func acquire(_ queue: SFTPTransfersViewModel, cost: Int) -> Bool {
        waiting.removeAll { $0.queue == nil }
        if available >= cost && (waiting.isEmpty || next === queue) {
            next = nil
            available -= cost
            return true
        }
        if !waiting.contains(where: { $0.queue === queue }) {
            waiting.append(Waiter(queue: queue, cost: cost))
        }
        return false
    }

    func release(_ cost: Int) {
        available += cost
        while let first = waiting.first {
            guard let queue = first.queue else { waiting.removeFirst(); continue }
            guard available >= first.cost else { break }
            waiting.removeFirst()
            next = queue
            queue.schedule()
            next = nil
        }
    }
}

/// A tab shares one SFTP connection across its file transfers. A directory owns
/// the slots while its engine schedules its children. Failures pause new admission.
@MainActor
public final class SFTPTransfersViewModel: ObservableObject {
    public let prompts: SSHConnectionPrompts
    @Published public private(set) var jobs: [SFTPTransferJob] = []
    @Published public private(set) var conflict: SFTPTransferConflict?
    @Published public private(set) var isPaused = false
    @Published public private(set) var enqueueError: SFTPTransferError?
    @Published public private(set) var completedRevision: UInt64 = 0
    private let engine: any SFTPFileTransferring
    private let connection: TransferConnectionOwner
    private let rendezvous = TransferConflictRendezvous()
    let uploaded = PassthroughSubject<(UUID, SFTPTransferRequest), Never>()
    var progressPanelVisible = true
    private let idleConnectionTimeout: Duration
    private var idleDisconnect: Task<Void, Never>?
    private let maxConcurrentFiles: Int
    private var active: [UUID: RunningTransfer] = [:]
    private var individuallyResumed = Set<UUID>()
    private var checkpoints: [UUID: SFTPTransferCheckpoint] = [:]
    private var forceClose: Task<Void, Never>?
    private var retirement: Task<Void, Never>?
    private var needsRetirement = false
    private var cleanup: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var closed = false
    private var draining = false

    public init(factory: any SFTPClientFactory, engine: any SFTPFileTransferring,
                prompts: SSHConnectionPrompts, maxConcurrentFiles: Int = SFTPTransferLimits.concurrentFiles,
                idleConnectionTimeout: Duration = .seconds(120)) {
        self.idleConnectionTimeout = idleConnectionTimeout
        self.engine = engine
        self.prompts = prompts
        self.maxConcurrentFiles = min(max(1, maxConcurrentFiles), SFTPTransferLimits.concurrentFiles)
        connection = TransferConnectionOwner(factory: factory, prompts: prompts)
        rendezvous.onChange = { [weak self] front, id, waiting in
            self?.conflict = front
            self?.update(id) { job in
                if waiting { job.phase = .waitingConflict }
                else if job.phase == .waitingConflict { job.phase = .running }
            }
        }
    }

    public var hasUnfinished: Bool { jobs.contains { !$0.phase.isFinished } }
    public var isActive: Bool { !active.isEmpty || retirement != nil }
    @Published public private(set) var hasWarnings = false
    public var acceptsNewJobs: Bool { !closed && !draining }

    /// Batches are accepted atomically. Finished clean history is pruned before
    /// the 100-item limit, while uncertain outcomes remain visible until reviewed.
    public func enqueue(_ requests: [SFTPTransferRequest], profile: ServerProfile) {
        enqueueError = nil
        guard acceptsNewJobs else { enqueueError = .notConnected; return }
        guard !requests.isEmpty else { return }
        guard Set(requests.map(\.id)).count == requests.count,
              !requests.contains(where: { request in jobs.contains { $0.id == request.id } }),
              !jobs.contains(where: { !$0.phase.isFinished && $0.profile != profile }) else {
            enqueueError = .invalidPath; return
        }
        let retained = jobs.filter { !$0.phase.isFinished || $0.hasWarning || $0.phase == .failed }
        guard requests.count <= 100, retained.count <= 100 - requests.count else {
            enqueueError = .queueLimit; return
        }
        jobs = retained + requests.map { SFTPTransferJob(request: $0, profile: profile) }
        schedule()
    }

    public func dismissEnqueueError() { enqueueError = nil }

    public func canPause(_ job: SFTPTransferJob) -> Bool {
        !job.request.isDirectory && engine is any SFTPResumableFileTransferring &&
            job.phase == .running && (job.progress == nil || job.progress?.stage == .transferring)
    }

    public func pause(id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), canPause(job), let run = active[id] else { return }
        run.stopDeadline = .now.advanced(by: .seconds(3))
        update(id) { $0.phase = .pausing; $0.bytesPerSecond = nil }
        Task { await run.cancellation.requestPause() }
        updateForceClose()
    }

    public func resume(id: UUID) {
        guard !closed, !draining, let job = jobs.first(where: { $0.id == id }),
              job.phase == .paused || job.phase == .interrupted else { return }
        update(id) { $0.phase = .queued; $0.connectionError = nil; $0.failure = nil }
        if isPaused, jobs.contains(where: { $0.id != id && $0.phase == .queued }) {
            individuallyResumed.insert(id)
        } else {
            isPaused = false
        }
        schedule()
    }

    public func cancel(id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.phase.isFinished else { return }
        individuallyResumed.remove(id)
        guard let run = active[id] else {
            if let checkpoint = checkpoints[id], let resumable = engine as? any SFTPResumableFileTransferring {
                discard(job, checkpoint: checkpoint, engine: resumable)
                return
            }
            update(id) { $0.phase = .cancelled }
            schedule()
            return
        }
        guard !run.cancelling else {
            if closed || draining {
                run.stopDeadline = run.stopDeadline ?? .now.advanced(by: .seconds(3))
                updateForceClose()
            }
            return
        }
        run.cancelling = true
        isPaused = true
        needsRetirement = true
        let authenticating = job.phase == .connecting
        run.stopDeadline = ContinuousClock.now.advanced(by: authenticating ? .zero : .seconds(3))
        update(id) { $0.phase = .cancelling }
        rendezvous.end(id)
        Task { await run.cancellation.requestCancellation() }
        if authenticating { prompts.cancelAll() }
        updateForceClose()
    }

    public func cancelAll() {
        isPaused = true
        for id in jobs.filter({ !$0.phase.isFinished }).map(\.id) { cancel(id: id) }
    }

    public func resume() {
        guard !closed, !draining, !isActive else { return }
        individuallyResumed.removeAll()
        isPaused = false
        schedule()
    }

    /// Warning-bearing results survive routine history clearing: their selected
    /// destinations or temporary paths still require the user's review.
    public func clearFinished() { jobs.removeAll { $0.phase.isFinished && !$0.hasWarning } }

    public func answerConflict(id: UUID, decision: SFTPTransferDecision) {
        rendezvous.answer(id: id, decision: decision)
    }

    public func close() {
        guard !closed else { return }
        closed = true
        cleanup = drain()
    }

    public func shutdown() async { close(); await cleanup?.value }

    /// Multiple close decisions share the same drain. Warning-bearing history
    /// remains available if the user keeps the tab after reviewing the result.
    public func cancelAndWait() async {
        if closed { await cleanup?.value; return }
        if let drainTask { await drainTask.value; return }
        draining = true
        objectWillChange.send()
        let task = drain()
        drainTask = task
        await task.value
        draining = false; drainTask = nil
        objectWillChange.send()
    }

    private func drain() -> Task<Void, Never> {
        idleDisconnect?.cancel(); idleDisconnect = nil
        cancelAll()
        let workers = active.values.compactMap(\.worker), connection = connection
        return Task { [weak self] in
            for worker in workers { await worker.value }
            await connection.retire().value
            await self?.retirement?.value
        }
    }

    fileprivate func schedule() {
        guard !closed, !draining, (!isPaused || !individuallyResumed.isEmpty),
              !needsRetirement, retirement == nil else { return }
        let limit = connection.client == nil ? 1 : min(maxConcurrentFiles, connection.handleLimit)
        guard active.count < limit else { return }
        var earlier: [SFTPTransferRequest] = []
        for job in jobs where !job.phase.isFinished {
            let ready = job.phase == .queued && (!isPaused || individuallyResumed.contains(job.id))
            if job.request.isDirectory {
                if ready && active.isEmpty && earlier.isEmpty { _ = start(job) }
                return
            }
            if ready && !earlier.contains(where: { Self.overlap($0, job.request) }) {
                guard start(job) else { return }
                if connection.client == nil || active.count >= limit { return }
            }
            earlier.append(job.request)
        }
    }

    // Reads of the same file can overlap. Writes to a shared name keep their
    // enqueue order, including when an earlier writer is itself waiting.
    private static func overlap(_ first: SFTPTransferRequest, _ second: SFTPTransferRequest) -> Bool {
        if first.direction == .upload || second.direction == .upload {
            if first.remotePath == second.remotePath { return true }
            if let a = first.remotePath.utf8String, let b = second.remotePath.utf8String,
               a.caseInsensitiveCompare(b) == .orderedSame { return true }
        }
        return (first.direction == .download || second.direction == .download)
            && first.localURL.path.caseInsensitiveCompare(second.localURL.path) == .orderedSame
    }

    private func start(_ job: SFTPTransferJob) -> Bool {
        if let profile = connection.profile, profile != job.profile {
            retireConnection()
            return false
        }
        let cost = job.request.isDirectory ? SFTPTransferLimits.concurrentFiles : 1
        let slots = WorkspaceTransferSlots.shared
        guard slots.acquire(self, cost: cost) else { return false }
        idleDisconnect?.cancel(); idleDisconnect = nil
        let ready = connection.client
        let run = RunningTransfer(), id = job.id
        let previous = checkpoints[id]
        active[id] = run
        individuallyResumed.remove(id)
        rendezvous.begin(id)
        update(id) { $0.phase = ready == nil ? .connecting : .running; $0.bytesPerSecond = nil }
        let engine = engine, connection = connection, rendezvous = rendezvous
        run.worker = Task { [weak self] in
            defer { slots.release(cost) }
            var enteredEngine = false
            var connected = ready
            do {
                guard !run.cancelling else { throw SFTPTransferError.cancelled }
                let client: any SFTPClient
                if let ready { client = ready }
                else {
                    client = try await connection.connect(to: job.profile)
                    connected = client
                    guard !run.cancelling else { throw SFTPTransferError.cancelled }
                    self?.update(id) { $0.phase = .running }
                    self?.schedule()
                }
                let meter = run.meter
                run.sampler = Task { [weak self] in
                    while !Task.isCancelled {
                        let interval: Duration = self?.progressPanelVisible == false ? .seconds(1) : .milliseconds(250)
                        do { try await Task.sleep(for: interval) } catch { return }
                        if let (value, speed) = await meter.sample(), !Task.isCancelled {
                            self?.update(id) {
                                if $0.phase == .running { $0.bytesPerSecond = speed }
                                $0.progress = value
                            }
                        }
                    }
                }
                enteredEngine = true
                let report: @Sendable (SFTPTransferProgress) async -> Void = { await meter.record($0) }
                let result: SFTPTransferOutcome
                if !job.request.isDirectory, let resumable = engine as? any SFTPResumableFileTransferring {
                    result = try await resumable.performResumable(job.request, checkpoint: previous, client: client,
                        cancellation: run.cancellation, progress: report)
                } else {
                    result = try await engine.perform(job.request, client: client, cancellation: run.cancellation,
                        progress: report, resolveConflict: { try await rendezvous.ask($0, for: id) })
                }
                run.sampler?.cancel()
                if let latest = await run.meter.latest { self?.update(id) { $0.progress = latest } }
                self?.complete(id, result: result)
            } catch {
                run.sampler?.cancel()
                if let latest = await run.meter.latest { self?.update(id) { $0.progress = latest } }
                let suspended = error as? SFTPTransferSuspended
                if let checkpoint = suspended?.checkpoint ?? (enteredEngine ? nil : previous) {
                    if run.cancelling || self == nil, let resumable = engine as? any SFTPResumableFileTransferring {
                        let residues = await resumable.discard(checkpoint, client: connected)
                        self?.markDiscarded(id, residues: residues)
                    } else {
                        let disconnected = suspended?.disconnected ?? true
                        self?.suspend(id, checkpoint: checkpoint, disconnected: disconnected, error: error)
                    }
                } else {
                    self?.fail(job, error: error, cancelled: run.cancelling)
                }
            }
            self?.finish(id)
        }
        return true
    }

    private func suspend(_ id: UUID, checkpoint: SFTPTransferCheckpoint, disconnected: Bool, error: any Error) {
        checkpoints[id] = checkpoint
        update(id) {
            $0.progress = SFTPTransferProgress(bytes: checkpoint.confirmedBytes, totalBytes: checkpoint.totalBytes)
            $0.phase = disconnected && $0.phase != .pausing ? .interrupted : .paused
            $0.connectionError = Self.connectionError(error)
        }
        if disconnected { isPaused = true; needsRetirement = true }
    }

    private func markDiscarded(_ id: UUID, residues: [SFTPTransferLocation]) {
        checkpoints.removeValue(forKey: id)
        update(id) {
            $0.phase = .cancelled
            $0.connectionError = nil
            $0.failure = SFTPTransferFailure(.cancelled, residues: residues)
        }
    }

    private func discard(_ job: SFTPTransferJob, checkpoint: SFTPTransferCheckpoint,
                         engine: any SFTPResumableFileTransferring) {
        let id = job.id, run = RunningTransfer(), connection = connection
        let retirement = retirement
        // Verifying a retained remote file needs a handle too. Reserve a free
        // slot, or wait for the already admitted work before opening it.
        let limit = connection.client == nil ? 1 : min(maxConcurrentFiles, connection.handleLimit)
        let blockers = active.count >= limit ? active.values.compactMap(\.worker) : []
        run.waitingForCleanupSlot = !blockers.isEmpty
        active[id] = run
        run.cancelling = true
        if closed || draining { run.stopDeadline = .now.advanced(by: .seconds(3)) }
        checkpoints.removeValue(forKey: id)
        update(id) { $0.phase = .cancelling }
        run.worker = Task { [weak self] in
            for blocker in blockers { await blocker.value }
            run.waitingForCleanupSlot = false
            await retirement?.value
            var client = connection.client
            if client == nil, case .remote = checkpoint.location,
               self?.acceptsNewJobs == true {
                client = try? await connection.connect(to: job.profile)
            }
            run.stopDeadline = run.stopDeadline ?? .now.advanced(by: .seconds(3))
            self?.updateForceClose()
            let residues = await engine.discard(checkpoint, client: client)
            self?.markDiscarded(id, residues: residues)
            self?.finish(id)
        }
        if closed || draining { updateForceClose() }
    }

    private func complete(_ id: UUID, result: SFTPTransferOutcome) {
        checkpoints.removeValue(forKey: id)
        update(id) { value in
            switch result {
            case .completed: value.phase = .completed
            case .completedAt(let destination): value.phase = .completed; value.resolvedDestination = destination
            case .skipped: value.phase = .skipped
            }
        }
        switch result {
        case .completed, .completedAt:
            completedRevision &+= 1
            if let job = jobs.first(where: { $0.id == id }), job.request.direction == .upload {
                uploaded.send((job.profile.id, job.request))
            }
        case .skipped: break
        }
    }

    private func fail(_ job: SFTPTransferJob, error: any Error, cancelled: Bool) {
        let failure = Self.failure(error, cancelled: cancelled || error is CancellationError)
        checkpoints.removeValue(forKey: job.id)
        update(job.id) {
            $0.phase = failure.reason == .cancelled ? .cancelled : .failed
            $0.failure = failure
            $0.connectionError = Self.connectionError(error)
        }
        if job.request.direction == .upload, failure.partialDirectory != nil {
            completedRevision &+= 1
            uploaded.send((job.profile.id, job.request))
        }
        isPaused = true
        needsRetirement = true
    }

    private func finish(_ id: UUID) {
        rendezvous.end(id)
        let run = active.removeValue(forKey: id)
        run?.worker = nil
        update(id) { $0.bytesPerSecond = nil }
        if active.isEmpty && needsRetirement {
            retireConnection()
        } else {
            updateForceClose()
            schedule()
            if active.isEmpty && !hasUnfinished && connection.client != nil && !closed && !draining {
                idleDisconnect?.cancel()
                idleDisconnect = Task { [weak self, idleConnectionTimeout] in
                    do { try await Task.sleep(for: idleConnectionTimeout) } catch { return }
                    guard let self, active.isEmpty, !hasUnfinished, !closed, !draining else { return }
                    retireConnection()
                }
            }
        }
    }

    private func retireConnection() {
        needsRetirement = false
        forceClose?.cancel(); forceClose = nil
        guard retirement == nil else { return }
        let cleanup = connection.retire()
        retirement = Task { [weak self] in
            await cleanup.value
            self?.retirement = nil
            self?.objectWillChange.send()
            self?.schedule()
        }
    }

    /// Force a transport closed only once no healthy transfer still uses it.
    /// If a sibling finishes later, the original cancellation deadline still applies.
    private func updateForceClose() {
        forceClose?.cancel(); forceClose = nil
        let usingConnection = active.values.filter { !$0.waitingForCleanupSlot }
        let deadlines = usingConnection.compactMap(\.stopDeadline)
        guard retirement == nil, deadlines.count == usingConnection.count, let deadline = deadlines.max() else { return }
        forceClose = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.retireConnection()
        }
    }

    private func update(_ id: UUID, _ body: (inout SFTPTransferJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let hadWarning = jobs[index].hasWarning
        body(&jobs[index])
        if hadWarning != jobs[index].hasWarning {
            let value = jobs.contains(where: \.hasWarning)
            if value != hasWarnings { hasWarnings = value }
        }
    }

    private nonisolated static func failure(_ error: any Error, cancelled: Bool) -> SFTPTransferFailure {
        // A cancellation request cannot turn an uncertain commit into an
        // ordinary cancellation or discard a temporary-file cleanup warning.
        if let failure = error as? SFTPTransferFailure { return failure }
        if let error = error as? SFTPTransferError { return SFTPTransferFailure(error) }
        if cancelled { return SFTPTransferFailure(.cancelled) }
        if let error = error as? SFTPError { return SFTPTransferFailure(.remote(error)) }
        return SFTPTransferFailure(.notConnected)
    }

    private nonisolated static func connectionError(_ error: any Error) -> (any Error)? {
        if error is SSHConnectionError || error is HostTrustError || error is SSHAuthenticationError || error is DockShellError {
            return error
        }
        return nil
    }

    deinit {
        idleDisconnect?.cancel()
        let runs = active, connection = connection, rendezvous = rendezvous, prompts = prompts
        let resumable = engine as? any SFTPResumableFileTransferring
        let paused = checkpoints.filter { runs[$0.key] == nil }.map(\.value)
        forceClose?.cancel()
        Task { @MainActor in
            prompts.cancelAll()
            for run in runs.values {
                run.cancelling = true
                run.sampler?.cancel()
                await run.cancellation.requestCancellation()
            }
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await connection.retire().value
            }
            for id in runs.keys { rendezvous.end(id) }
            if let resumable {
                for checkpoint in paused { _ = await resumable.discard(checkpoint, client: connection.client) }
            }
            for run in runs.values { await run.worker?.value }
            deadline.cancel()
            await connection.retire().value
        }
    }
}
