import Combine
import DockShellDomain
import DockShellFeatures
import DockShellTerminalUI
import Foundation

private struct M92QueueFailure: Error, CustomStringConvertible { let description: String }

@MainActor
private final class M92WeakTransfers {
    weak var value: SFTPTransfersViewModel?
    init(_ value: SFTPTransfersViewModel?) { self.value = value }
}

private actor M92QueueClient: SFTPClient {
    let capabilities: SFTPCapabilities
    private var closed = false
    init(maximumOpenHandles: Int = 16) {
        capabilities = SFTPCapabilities(supportsAtomicRename: true, maximumOpenHandles: maximumOpenHandles)
    }
    func isClosed() -> Bool { closed }
    func shutdown() { closed = true }
    private(set) var listings = 0
    func canonicalPath(_ path: RemotePath) throws -> RemotePath {
        path.utf8String == "." ? try RemotePath("/captured/中文") : path
    }
    func listDirectory(_ path: RemotePath, maximumEntries: Int) throws -> [SFTPDirectoryEntry] { listings += 1; return [] }
    func openFile(_ path: RemotePath, options: SFTPOpenOptions, permissions: UInt32) throws -> SFTPHandle { throw SFTPError.unsupportedOperation }
    func read(_ handle: SFTPHandle, offset: UInt64, maximumBytes: Int) throws -> Data? { throw SFTPError.unsupportedOperation }
    func write(_ handle: SFTPHandle, offset: UInt64, data: Data) throws { throw SFTPError.unsupportedOperation }
    func closeHandle(_ handle: SFTPHandle) throws { throw SFTPError.unsupportedOperation }
    func removeFile(_ path: RemotePath) throws { throw SFTPError.unsupportedOperation }
    func createDirectory(_ path: RemotePath, permissions: UInt32) throws { throw SFTPError.unsupportedOperation }
    func removeDirectory(_ path: RemotePath) throws { throw SFTPError.unsupportedOperation }
    func rename(_ source: RemotePath, to destination: RemotePath, replaceExisting: Bool) throws { throw SFTPError.unsupportedOperation }
}

/// Deliberately returns a client after cancellation when gated, exercising the
/// ownership boundary rather than relying on a cooperative test factory.
private actor M92QueueFactory: SFTPClientFactory {
    private let clients: [M92QueueClient]
    private let prompts: SSHConnectionPrompts?
    private var calls = 0
    private var gateNext = false
    private var gate: CheckedContinuation<Void, Never>?
    private var holding = false
    private var previousRetired = true
    init(_ clients: [M92QueueClient], prompts: SSHConnectionPrompts? = nil) {
        self.clients = clients; self.prompts = prompts
    }
    func holdNext() { gateNext = true }
    func isHolding() -> Bool { holding }
    func release() { let value = gate; gate = nil; value?.resume() }
    func count() -> Int { calls }
    func serialCleanup() -> Bool { previousRetired }
    func connect(to profile: ServerProfile) async throws -> any SFTPClient {
        let index = calls
        calls += 1
        guard index < clients.count else { throw SSHConnectionError.connectionFailed }
        if index > 0 {
            let retired = await clients[index - 1].isClosed()
            previousRetired = previousRetired && retired
        }
        if let prompts { _ = try await prompts.password(for: profile) }
        if gateNext {
            gateNext = false; holding = true
            await withCheckedContinuation { gate = $0 }
            holding = false
        }
        return clients[index]
    }
}

/// Captures a known confirmed prefix while exposing a larger optimistic progress value.
actor M92ResumableQueueEngine: SFTPResumableFileTransferring {
    private(set) var started = Set<UUID>()
    private(set) var resumed: [UUID: UInt64] = [:]
    private(set) var discarded: [UUID] = []
    private let checkpoints: [UUID: SFTPTransferCheckpoint]
    init(checkpoints: [SFTPTransferCheckpoint] = []) {
        self.checkpoints = Dictionary(uniqueKeysWithValues: checkpoints.map { ($0.requestID, $0) })
    }
    private var interrupted = Set<UUID>()
    func interrupt(_ ids: [UUID]) { interrupted.formUnion(ids) }

    func perform(_ request: SFTPTransferRequest, client: any SFTPClient, cancellation: SFTPTransferCancellation,
                 progress: @escaping @Sendable (SFTPTransferProgress) async -> Void,
                 resolveConflict: @escaping @Sendable (SFTPTransferConflict) async throws -> SFTPTransferDecision
    ) async throws -> SFTPTransferOutcome { throw SFTPTransferError.unsupportedFile }

    func performResumable(_ request: SFTPTransferRequest, checkpoint: SFTPTransferCheckpoint?, client: any SFTPClient,
                         cancellation: SFTPTransferCancellation,
                         progress: @escaping @Sendable (SFTPTransferProgress) async -> Void) async throws -> SFTPTransferOutcome {
        started.insert(request.id)
        if let checkpoint {
            resumed[request.id] = checkpoint.confirmedBytes
            return .completed
        }
        var bytes: UInt64 = 0
        while true {
            if await cancellation.isCancelled() { throw SFTPTransferError.cancelled }
            let lost = interrupted.contains(request.id)
            if await cancellation.isPauseRequested() || lost {
                throw SFTPTransferSuspended(checkpoint: checkpoints[request.id] ?? .init(request: request), disconnected: lost)
            }
            await progress(.init(bytes: bytes, totalBytes: 1_000_000))
            bytes += 1_000
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func discard(_ checkpoint: SFTPTransferCheckpoint, client: (any SFTPClient)?) async -> [SFTPTransferLocation] {
        discarded.append(checkpoint.requestID)
        guard client == nil, let location = checkpoint.location else { return [] }
        return [location]
    }
}

private actor M92QueueEngine: SFTPFileTransferring {
    enum Behavior: Sendable { case complete, progressBurst, gated(UInt64), conflict(Bool), cooperativeCancel, stalled, acknowledgedAfterCancel, uncertain, drainGate }
    private let behaviors: [UUID: Behavior]
    private var requests: [SFTPTransferRequest] = []
    private var active = Set<UUID>()
    private var released = Set<UUID>()
    private var maximumActive = 0
    private var taskWasCancelled = false
    private var decisions: [String] = []
    private var drainGate: CheckedContinuation<Void, Never>?
    init(_ behaviors: [UUID: Behavior] = [:]) { self.behaviors = behaviors }
    func recorded() -> [SFTPTransferRequest] { requests }
    func isActive(_ id: UUID) -> Bool { active.contains(id) }
    func maximumConcurrent() -> Int { maximumActive }
    func finish(_ id: UUID) { released.insert(id) }
    func sawTaskCancellation() -> Bool { taskWasCancelled }
    func recordedDecisions() -> [String] { decisions }
    func isDraining() -> Bool { drainGate != nil }
    func releaseDrain() { let gate = drainGate; drainGate = nil; gate?.resume() }

    func perform(_ request: SFTPTransferRequest, client: any SFTPClient,
                 cancellation: SFTPTransferCancellation,
                 progress: @escaping @Sendable (SFTPTransferProgress) async -> Void,
                 resolveConflict: @escaping @Sendable (SFTPTransferConflict) async throws -> SFTPTransferDecision
    ) async throws -> SFTPTransferOutcome {
        requests.append(request); active.insert(request.id)
        maximumActive = max(maximumActive, active.count)
        defer { active.remove(request.id) }
        switch behaviors[request.id] ?? .complete {
        case .complete:
            await progress(SFTPTransferProgress(bytes: 10, totalBytes: 10, stage: .committing))
            return .completed
        case .gated(let bytes):
            guard let peer = client as? M92QueueClient else { throw SFTPTransferError.notConnected }
            await progress(SFTPTransferProgress(bytes: bytes, totalBytes: 100))
            while !released.contains(request.id) {
                try await cancellation.check()
                guard !(await peer.isClosed()) else { throw SFTPTransferError.notConnected }
                try await Task.sleep(for: .milliseconds(5))
            }
            try await cancellation.check()
            guard !(await peer.isClosed()) else { throw SFTPTransferError.notConnected }
            return .completed
        case .progressBurst:
            for byte in 0..<2_000 {
                await progress(SFTPTransferProgress(bytes: UInt64(byte), totalBytes: 2_000))
            }
            await progress(SFTPTransferProgress(bytes: 2_000, totalBytes: 2_000, stage: .committing))
            return .completed
        case .conflict(let replace):
            let value = SFTPTransferConflict(requestID: request.id, destinationName: Data("existing.txt".utf8),
                direction: request.direction, canReplace: replace)
            let decision = try await resolveConflict(value)
            switch decision {
            case .skip: decisions.append("skip"); return .skipped
            case .replace: decisions.append("replace"); return .completed
            case .rename(let name): decisions.append("rename:" + name); return .completed
            }
        case .cooperativeCancel:
            while !(await cancellation.isCancelled()) { try await Task.sleep(for: .milliseconds(5)) }
            taskWasCancelled = Task.isCancelled
            await progress(SFTPTransferProgress(bytes: 5, totalBytes: 10, stage: .cleaning))
            throw SFTPTransferFailure(.cancelled,
                residues: [.remote(try RemotePath("/selected/.dockshell-owned.part"))])
        case .stalled:
            guard let peer = client as? M92QueueClient else { throw SFTPTransferError.notConnected }
            while !(await peer.isClosed()) { try await Task.sleep(for: .milliseconds(5)) }
            throw SFTPTransferFailure(.cancelled,
                residues: [.remote(try RemotePath("/selected/.dockshell-stalled.part"))])
        case .acknowledgedAfterCancel:
            await progress(SFTPTransferProgress(bytes: 10, totalBytes: 10, stage: .committing))
            while !(await cancellation.isCancelled()) { try await Task.sleep(for: .milliseconds(5)) }
            return .completedAt(.remote(try RemotePath("/selected/confirmed-renamed.txt")))
        case .uncertain:
            throw SFTPTransferFailure(.commitUncertain,
                residues: [.remote(try RemotePath("/selected/.dockshell-uncertain.part"))],
                uncertainDestination: .remote(request.remotePath))
        case .drainGate:
            while !(await cancellation.isCancelled()) { try await Task.sleep(for: .milliseconds(5)) }
            await withCheckedContinuation { drainGate = $0 }
            throw SFTPTransferFailure(.cancelled,
                residues: [.remote(try RemotePath("/selected/.dockshell-close-warning.part"))])
        }
    }
}

private struct M92UnattachedTerminalTransport: SSHTransport {
    func connect(to profile: ServerProfile) async throws -> any SSHConnection {
        throw SSHConnectionError.connectionFailed
    }
}

@MainActor
private final class M92QueueTabFactory: TerminalSessionFactory {
    struct Record {
        let session: TerminalTabSession
        let queue: SFTPTransfersViewModel
        let engine: M92QueueEngine
        let peers: [M92QueueClient]
    }
    private let behaviors: [[UUID: M92QueueEngine.Behavior]]
    private(set) var records: [Record] = []
    init(_ behaviors: [[UUID: M92QueueEngine.Behavior]]) { self.behaviors = behaviors }
    func makeSession() -> TerminalTabSession {
        let peers = [M92QueueClient(), M92QueueClient()]
        let engine = M92QueueEngine(behaviors[records.count])
        let queue = SFTPTransfersViewModel(factory: M92QueueFactory(peers), engine: engine, prompts: SSHConnectionPrompts())
        let browser = SFTPBrowserViewModel(factory: M92QueueFactory([M92QueueClient()]),
            prompts: SSHConnectionPrompts(), transfers: queue)
        let session = TerminalTabSession(controller: SSHSessionController(transport: M92UnattachedTerminalTransport()),
            prompts: SSHConnectionPrompts(), files: browser)
        records.append(Record(session: session, queue: queue, engine: engine, peers: peers))
        return session
    }
}

@MainActor
enum M92TransferQueueVerification {
    static func run() async throws {
        try await verifyParallelScheduling()
        try await verifyWorkspaceBudgetAndIdleRetirement()
        try await verifyUploadRefresh()
        try await verifyServerHandleLimit()
        try await verifyTargetOrdering()
        try await verifyReadAfterWrite()
        try await verifyFolderBarrier()
        try await verifySerialAndProgress()
        try await verifyFilePauseAndRecovery()
        try await verifyConflictDecisions()
        try await verifyCancellationAndWarnings()
        try await verifyCommitOutcomes()
        try await verifyDraining()
        try await verifyLateConnect()
        try await verifyConcurrentEnqueueDuringReconnect()
        try await verifyPromptCancellation()
        try await verifyOwnerCleanup()
        try await verifyTabCloseDecisions()
        try await verifyLimits()
        print("PASS SFTP parallel queue: three mixed transfers, negotiated handle limit, one authentication, per-job progress, isolated cancellation, ordered uploads and exclusive folder budget")
        print("PASS M9.2 queue: lazy connection, captured endpoints, bounded history and coalesced final progress")
        print("PASS M9.2 queue decisions: scoped conflict IDs, skip/rename/replace, cancellation pauses and warning retention")
        print("PASS M9.2 queue lifecycle: cooperative/forced cancellation, stale passwords, late-client retirement and owner cleanup")
    }

    private static func profile(_ name: String = "queue") -> ServerProfile {
        ServerProfile(name: name, host: "queue.invalid", username: "fixture", authentication: .agent)
    }
    private static func request(_ name: String = "file") throws -> SFTPTransferRequest {
        SFTPTransferRequest(direction: .upload, localURL: URL(fileURLWithPath: "/selected/" + name),
                            remotePath: try RemotePath("/captured/中文/" + name))
    }
    private static func phase(_ model: SFTPTransfersViewModel, _ id: UUID) -> SFTPTransferJobPhase? {
        model.jobs.first { $0.id == id }?.phase
    }

    private static func verifyParallelScheduling() async throws {
        let prompts = SSHConnectionPrompts(), peer = M92QueueClient()
        let factory = M92QueueFactory([peer, M92QueueClient()], prompts: prompts)
        let requests = try (0..<5).map { index in
            SFTPTransferRequest(direction: index.isMultiple(of: 2) ? .upload : .download,
                localURL: URL(fileURLWithPath: "/selected/job-\(index)"),
                remotePath: try RemotePath("/remote/job-\(index)"))
        }
        let gates = Dictionary(uniqueKeysWithValues: requests.enumerated().map { index, request in
            (request.id, M92QueueEngine.Behavior.gated(UInt64(index + 1)))
        })
        let engine = M92QueueEngine(gates)
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: prompts)
        model.enqueue(requests, profile: profile())
        try await wait("The batch did not request authentication") { prompts.passwordRequest != nil }
        prompts.answerPassword(id: prompts.passwordRequest!.id, bytes: Data("synthetic-transfer".utf8))
        try await wait("Three independent files did not overlap with isolated progress") {
            model.jobs.prefix(3).map { $0.progress?.bytes } == [1, 2, 3]
        }
        try check(await factory.count() == 1 && model.jobs.suffix(2).allSatisfy { $0.phase == .queued },
                  "A parallel batch opened additional connections or started too many files")
        await engine.finish(requests[0].id)
        try await wait("The next file did not occupy the freed slot") { model.jobs[3].progress?.bytes == 4 }
        model.cancel(id: requests[1].id)
        try await wait("The cancelled file did not finish while its siblings remained active") {
            model.jobs[1].phase == .cancelled
        }
        try check(model.isPaused && model.jobs.map(\.phase) == [.completed, .cancelled, .running, .running, .queued],
                  "Cancelling one parallel file changed its siblings or admitted new work")
        try check(!(await peer.isClosed()), "Cancelling one job closed the shared client under its siblings")
        await engine.finish(requests[2].id)
        await engine.finish(requests[3].id)
        try await wait("Healthy siblings did not commit after another job was cancelled") {
            !model.isActive && model.jobs[2].phase == .completed && model.jobs[3].phase == .completed
        }
        model.resume()
        try await wait("Explicit resume did not admit the last file") {
            prompts.passwordRequest != nil || model.jobs[4].progress != nil
        }
        if let prompt = prompts.passwordRequest {
            prompts.answerPassword(id: prompt.id, bytes: Data("synthetic-transfer".utf8))
        }
        await engine.finish(requests[4].id)
        try await wait("The last file did not complete") { model.jobs[4].phase == .completed && !model.isActive }
        try check(await engine.maximumConcurrent() == 3 && model.completedRevision == 4,
                  "The default transfer limit or committed job count changed")
        await model.shutdown()
    }

    private static func verifyWorkspaceBudgetAndIdleRetirement() async throws {
        let items = try (0..<9).map { try request("workspace-\($0)") }
        let engine = M92QueueEngine(Dictionary(uniqueKeysWithValues: items.map { ($0.id, .gated(100)) }))
        let peers = (0..<3).map { _ in M92QueueClient() }
        let queues = peers.map { SFTPTransfersViewModel(factory: M92QueueFactory([$0]), engine: engine,
            prompts: SSHConnectionPrompts(), idleConnectionTimeout: .milliseconds(80)) }
        for index in queues.indices {
            queues[index].enqueue(Array(items[index * 3..<(index + 1) * 3]), profile: profile())
        }
        try await wait("Six workspace slots were not used") { await engine.recorded().count >= 6 }
        try check(await engine.recorded().count == 6, "More than six files admitted")
        for item in items { await engine.finish(item.id) }
        try await wait("Global admission stranded a queue") { queues.allSatisfy { !$0.hasUnfinished && !$0.isActive } }
        try check(await engine.maximumConcurrent() == 6, "Workspace concurrency exceeded its budget")
        for peer in peers { try await wait("Empty queue retained the SFTP connection") { await peer.isClosed() } }
        for queue in queues { await queue.shutdown() }
        print("PASS cross-tab SFTP: six shared slots, queued transfers drain, idle clients retire")
    }

    private static func verifyUploadRefresh() async throws {
        let upload = try request("upload")
        let download = SFTPTransferRequest(direction: .download, localURL: URL(fileURLWithPath: "/selected/download"),
                                            remotePath: try RemotePath("/captured/中文/download"))
        let engine = M92QueueEngine([upload.id: .gated(100), download.id: .gated(100)])
        let queue = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient()]), engine: engine,
                                           prompts: SSHConnectionPrompts())
        let peer = M92QueueClient(), server = profile()
        let browser = SFTPBrowserViewModel(factory: M92QueueFactory([peer]), prompts: SSHConnectionPrompts(), transfers: queue)
        browser.start(profile: server)
        try await wait("Missing directory listing") { browser.canNavigate && !browser.isLoading }
        queue.enqueue([upload, download], profile: server)
        try await wait("Expected two concurrent transfers") { await engine.recorded().count == 2 }
        await engine.finish(download.id)
        try await wait("Download did not complete") { queue.completedRevision == 1 }
        try check(await peer.listings == 1, "Download refreshed the remote directory")
        await engine.finish(upload.id)
        try await wait("Earlier upload finishing last did not refresh its directory") { await peer.listings == 2 }
        await queue.shutdown()
        browser.close()
    }

    private static func verifyServerHandleLimit() async throws {
        let requests = try (0..<4).map { try request("limited-\($0)") }
        let factory = M92QueueFactory([M92QueueClient(maximumOpenHandles: 1)])
        let engine = M92QueueEngine(Dictionary(uniqueKeysWithValues: requests.map { ($0.id, .gated(1)) }))
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue(requests, profile: profile())
        for (index, request) in requests.enumerated() {
            try await wait("A file did not start under the negotiated limit") { await engine.isActive(request.id) }
            try check(model.jobs.dropFirst(index + 1).allSatisfy { $0.phase == .queued },
                      "The scheduler admitted more files than the server permits handles")
            await engine.finish(request.id)
        }
        try await wait("The one-handle batch did not finish") { !model.hasUnfinished }
        let peak = await engine.maximumConcurrent(), logins = await factory.count()
        try check(peak == 1 && logins == 1 && model.jobs.allSatisfy { $0.phase == .completed },
                  "A one-handle server did not finish on a single authenticated connection")
        await model.shutdown()
    }

    private static func verifyTargetOrdering() async throws {
        let target = try RemotePath("/shared/result.txt")
        let writes = (0..<3).map { index in
            SFTPTransferRequest(direction: .upload, localURL: URL(fileURLWithPath: "/source/\(index)"), remotePath: target)
        }
        let other = try request("unrelated")
        let engine = M92QueueEngine(Dictionary(uniqueKeysWithValues: writes.map { ($0.id, .gated(1)) }))
        let model = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient()]), engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue(writes + [other], profile: profile())
        try await wait("A conflicting upload blocked an unrelated target") {
            phase(model, other.id) == .completed && phase(model, writes[0].id) == .running
        }
        for (index, write) in writes.enumerated() {
            try await wait("An ordered upload did not enter its slot") { await engine.isActive(write.id) }
            try check(writes.dropFirst(index + 1).allSatisfy { phase(model, $0.id) == .queued },
                      "More than one writer targeted the same remote file")
            await engine.finish(write.id)
        }
        try await wait("Conflicting uploads did not drain") { model.jobs.allSatisfy { $0.phase == .completed } }
        let starts = await engine.recorded()
        try check(starts.filter { $0.remotePath == target }.map(\.id) == writes.map(\.id),
                  "Same-target uploads did not commit in enqueue order")
        await model.shutdown()
    }

    private static func verifyFolderBarrier() async throws {
        let before = try request("before"), after = try request("after")
        let folder = SFTPTransferRequest(direction: .download, localURL: URL(fileURLWithPath: "/selected/folder"),
                                         remotePath: try RemotePath("/remote/folder"), isDirectory: true)
        let engine = M92QueueEngine([before.id: .gated(1), folder.id: .gated(2)])
        let model = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient()]), engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue([before, folder, after], profile: profile())
        try await wait("The file before the folder did not start") { await engine.isActive(before.id) }
        try check(model.jobs.map(\.phase) == [.running, .queued, .queued],
                  "A folder or later file bypassed the tab's shared file budget")
        await engine.finish(before.id)
        try await wait("The folder did not start after earlier files completed") { await engine.isActive(folder.id) }
        try check(model.jobs.map(\.phase) == [.completed, .running, .queued], "Another top-level job overlapped the folder")
        await engine.finish(folder.id)
        try await wait("The file after the folder did not complete") { model.jobs.allSatisfy { $0.phase == .completed } }
        await model.shutdown()
    }

    private static func verifyReadAfterWrite() async throws {
        let upload = try request("data")
        let localCopy = URL(fileURLWithPath: "/download/copy.txt")
        let download = SFTPTransferRequest(direction: .download, localURL: localCopy, remotePath: upload.remotePath)
        let copy = SFTPTransferRequest(direction: .upload, localURL: localCopy, remotePath: try RemotePath("/other/copy.txt"))
        let independent = try request("independent")
        let engine = M92QueueEngine([upload.id: .gated(1), download.id: .gated(2)])
        let model = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient()]), engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue([upload, download, copy, independent], profile: profile())
        try await wait("An independent job was held behind an upload/download dependency") {
            phase(model, independent.id) == .completed
        }
        try check(model.jobs.map(\.phase) == [.running, .queued, .queued, .completed],
                  "A download read an uncommitted upload or a later upload bypassed its pending local writer")
        await engine.finish(upload.id)
        try await wait("The dependent download did not start after its source was committed") { await engine.isActive(download.id) }
        try check(phase(model, copy.id) == .queued, "A file was uploaded before its download completed")
        await engine.finish(download.id)
        try await wait("The mixed dependent jobs did not finish") { model.jobs.allSatisfy { $0.phase == .completed } }
        await model.shutdown()
    }

    private static func verifySerialAndProgress() async throws {
        let clients = [M92QueueClient()], factory = M92QueueFactory(clients)
        let first = try request("burst"), second = try request("second")
        let engine = M92QueueEngine([first.id: .progressBurst])
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts(), maxConcurrentFiles: 1)
        try check(await factory.count() == 0, "A transfer connection was created before a file selection")
        var publications = 0
        let observation = model.$jobs.sink { jobs in if jobs.contains(where: { $0.progress != nil }) { publications += 1 } }
        model.enqueue([first, second], profile: profile())
        try await wait("Queued transfers did not finish in order") { model.jobs.count == 2 && model.jobs.allSatisfy { $0.phase == .completed } }
        let recorded = await engine.recorded()
        try check(recorded.map(\.id) == [first.id, second.id] && recorded.map(\.remotePath) == [first.remotePath, second.remotePath]
                  && recorded.map(\.localURL) == [first.localURL, second.localURL], "A queued endpoint or order changed")
        let connectionCount = await factory.count(), maximumActive = await engine.maximumConcurrent()
        try check(connectionCount == 1 && maximumActive == 1,
                  "One serial batch created multiple transfer connections or concurrent jobs")
        try check(publications < 100 && model.jobs[0].progress?.bytes == 2_000 && model.completedRevision == 2,
                  "Progress was published for every chunk or its final state was lost")
        observation.cancel()
        await model.shutdown()
        try check(await clients[0].isClosed(), "Finished transfer connection was not closed by its owner")
    }

    private static func verifyFilePauseAndRecovery() async throws {
        let fm = FileManager.default, local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 42, count: 2_097_333).write(to: local)
        defer { try? fm.removeItem(at: local) }
        var fixtures: [SFTPTransferCheckpoint] = []
        for name in ["pause-and-continue", "same-connection", "cancel-offline", "unreachable"] {
            let job = SFTPTransferRequest(direction: .upload, localURL: local, remotePath: try RemotePath("/captured/" + name))
            fixtures.append(try await M92FileTransferVerification.uploadCheckpointFixture(for: job))
        }
        let selected = fixtures[0].request, sibling = fixtures[1].request, offline = fixtures[2].request
        let queued = SFTPTransferRequest(direction: .upload, localURL: selected.localURL, remotePath: selected.remotePath)
        let clients = [M92QueueClient(), M92QueueClient()], factory = M92QueueFactory(clients)
        let engine = M92ResumableQueueEngine(checkpoints: fixtures)
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue([selected, sibling, offline, queued], profile: profile())
        try await wait("Running jobs did not publish a measured speed and known-size ETA") {
            (model.jobs[0].bytesPerSecond ?? 0) > 0 && (model.jobs[0].remainingSeconds ?? 0) > 0
        }
        model.pause(id: selected.id)
        try await wait("A file pause did not retain its confirmed prefix") {
            model.jobs[0].phase == .paused && model.jobs[0].progress?.bytes == fixtures[0].confirmedBytes && model.jobs[0].bytesPerSecond == nil
        }
        try check(model.jobs[3].phase == .queued && model.jobs[1].phase == .running && !model.isPaused,
                  "Pausing a file crossed a same-path dependency or stopped its sibling")
        await engine.interrupt([sibling.id, offline.id])
        try await wait("Interrupted siblings did not preserve checkpoints and retire their shared connection") {
            model.jobs[1].phase == .interrupted && model.jobs[2].phase == .interrupted && !model.isActive
        }
        try check(await clients[0].isClosed(), "A disconnected client remained available for resumption")
        model.resume(id: sibling.id)
        try await wait("Resumed job did not reuse the selected checkpoint") { model.jobs[1].phase == .completed }
        try check(await engine.resumed[sibling.id] == fixtures[1].confirmedBytes && model.jobs[0].phase == .paused && model.jobs[3].phase == .queued,
                  "Per-file resume unwound the pause on another transfer or lost its offset")
        model.cancel(id: selected.id)
        try await wait("Cancelling a paused file did not release its registered partial") { model.jobs[0].phase == .cancelled }
        try check(await engine.discarded == [selected.id] && model.jobs[0].failure?.residues.isEmpty == true,
                  "Explicit cancellation failed to discard the remote partial using the live connection")
        await model.cancelAndWait()
        try check(await engine.discarded.contains(offline.id) && !model.hasUnfinished,
                  "Closing a tab lost an interrupted file's cleanup or left the transfer unfinished")
        await model.shutdown()

        let unreachable = fixtures[3].request, offlineEngine = M92ResumableQueueEngine(checkpoints: [fixtures[3]])
        let unavailableFactory = M92QueueFactory([M92QueueClient()])
        let stalled = SFTPTransfersViewModel(factory: unavailableFactory, engine: offlineEngine, prompts: SSHConnectionPrompts())
        stalled.enqueue([unreachable], profile: profile())
        try await wait("Offline cleanup fixture never started") { await offlineEngine.started.contains(unreachable.id) }
        await offlineEngine.interrupt([unreachable.id])
        try await wait("Offline cleanup fixture did not suspend") { stalled.jobs[0].phase == .interrupted && !stalled.isActive }
        stalled.resume(id: unreachable.id)
        try await wait("Failed reauthentication dropped a previous checkpoint") {
            let calls = await unavailableFactory.count()
            return calls == 2 && stalled.jobs[0].phase == .interrupted && !stalled.isActive
        }
        stalled.cancel(id: unreachable.id)
        try await wait("Offline cancellation failed to report the exact remote staging residue") {
            stalled.jobs[0].phase == .cancelled && stalled.jobs[0].failure?.residues.count == 1
        }
        stalled.clearFinished()
        try check(stalled.hasWarnings && stalled.jobs.count == 1, "Offline cleanup silently discarded its warning")
        await stalled.shutdown()
        print("PASS resumable queue: independent file pause, speed/ETA, confirmed offsets, reconnection, path ordering and partial cleanup")
    }

    private static func verifyConflictDecisions() async throws {
        let selections = try (0..<3).map { try request("conflict-\($0)") }
        let engine = M92QueueEngine([selections[0].id: .conflict(false), selections[1].id: .conflict(true), selections[2].id: .conflict(true)])
        let model = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient()]), engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue(selections, profile: profile())
        try await wait("Parallel conflicts did not reach one shared decision UI") {
            let active = await engine.maximumConcurrent()
            return active == 3 && model.conflict != nil
        }
        var answered = Set<UUID>(), previous = UUID()
        for _ in selections {
            try await wait("A waiting conflict was lost") {
                guard let conflict = model.conflict else { return false }
                return !answered.contains(conflict.requestID)
            }
            let conflict = model.conflict!
            model.answerConflict(id: previous, decision: .skip)
            try check(model.conflict?.id == conflict.id, "A stale answer crossed into a different job")
            if conflict.requestID == selections[0].id {
                model.answerConflict(id: conflict.id, decision: .replace)
                try check(model.conflict?.id == conflict.id, "An unavailable replacement was accepted")
                model.answerConflict(id: conflict.id, decision: .rename("另存 😀.txt"))
            } else {
                model.answerConflict(id: conflict.id, decision: conflict.requestID == selections[1].id ? .skip : .replace)
            }
            answered.insert(conflict.requestID)
            previous = conflict.id
        }
        try await wait("Conflict decisions did not finish the queue") { model.jobs.allSatisfy { $0.phase.isFinished } }
        let decisions = await engine.recordedDecisions()
        try check(model.jobs.map(\.phase) == [.completed, .skipped, .completed]
                  && Set(decisions) == ["rename:另存 😀.txt", "skip", "replace"],
                  "Concurrent skip, rename and replacement decisions were delivered to the wrong files")
        await model.shutdown()
    }

    private static func verifyCancellationAndWarnings() async throws {
        let first = try request("cancel"), second = try request("after-cancel")
        let clients = [M92QueueClient(), M92QueueClient()], factory = M92QueueFactory(clients)
        let engine = M92QueueEngine([first.id: .cooperativeCancel])
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts(), maxConcurrentFiles: 1)
        model.enqueue([first, second], profile: profile())
        try await wait("The cooperative transfer did not start") { await engine.isActive(first.id) }
        model.cancel(id: first.id)
        try await wait("Cooperative cancellation did not finish its owned cleanup") { phase(model, first.id) == .cancelled && !model.isActive }
        let taskWasCancelled = await engine.sawTaskCancellation()
        try check(model.isPaused && phase(model, second.id) == .queued && !taskWasCancelled,
                  "Cancellation destroyed an in-flight RPC or silently started the next login")
        model.clearFinished()
        try check(model.jobs.first { $0.id == first.id }?.failure?.residues.count == 1,
                  "A canceled transfer's residual-file warning was discarded")
        model.resume()
        try await wait("An explicit resume did not start the remaining work") { phase(model, second.id) == .completed }
        let calls = await factory.count(), serial = await factory.serialCleanup()
        try check(calls == 2 && serial, "Resume authenticated before the old client retired")
        await model.shutdown()

        let stalled = try request("stalled"), healthy = try request("healthy"), peer = M92QueueClient()
        let stalledEngine = M92QueueEngine([stalled.id: .stalled, healthy.id: .gated(1)])
        let stalledModel = SFTPTransfersViewModel(factory: M92QueueFactory([peer]), engine: stalledEngine, prompts: SSHConnectionPrompts())
        stalledModel.enqueue([stalled, healthy], profile: profile())
        try await wait("The slow-peer fixture did not fill both slots") { await stalledEngine.maximumConcurrent() == 2 }
        stalledModel.cancel(id: stalled.id)
        try await Task.sleep(for: .milliseconds(3_200))
        try check(!(await peer.isClosed()) && phase(stalledModel, healthy.id) == .running,
                  "The cancellation deadline closed the connection under a healthy sibling")
        await stalledEngine.finish(healthy.id)
        try await wait("An unresponsive peer was not retired after the cancellation deadline", seconds: 6) {
            phase(stalledModel, stalled.id) == .cancelled && !stalledModel.isActive
        }
        try check(await peer.isClosed() && phase(stalledModel, healthy.id) == .completed,
                  "The stalled job prevented its healthy sibling from committing")
        await stalledModel.shutdown()
    }

    private static func verifyLateConnect() async throws {
        let clients = [M92QueueClient(), M92QueueClient()], factory = M92QueueFactory(clients)
        await factory.holdNext()
        let model = SFTPTransfersViewModel(factory: factory, engine: M92QueueEngine(), prompts: SSHConnectionPrompts(), maxConcurrentFiles: 1)
        let first = try request("late"), next = try request("next")
        model.enqueue([first, next], profile: profile())
        try await wait("The late connection fixture did not park") { await factory.isHolding() }
        model.cancel(id: first.id)
        model.resume()
        try check(await factory.count() == 1 && phase(model, next.id) == .queued,
                  "A canceled connection was replaced before late ownership was known")
        await factory.release()
        try await wait("The late client was not retired") { phase(model, first.id) == .cancelled && !model.isActive }
        try check(await clients[0].isClosed(), "A client returned after cancellation remained open")
        model.resume()
        try await wait("The next job did not connect after late retirement") { phase(model, next.id) == .completed }
        try check(await factory.serialCleanup(), "The replacement client started before late retirement")
        await model.shutdown()
    }

    private static func verifyCommitOutcomes() async throws {
        let acknowledged = try request("acknowledged"), uncertain = try request("uncertain")
        let engine = M92QueueEngine([acknowledged.id: .acknowledgedAfterCancel, uncertain.id: .uncertain])
        let model = SFTPTransfersViewModel(factory: M92QueueFactory([M92QueueClient(), M92QueueClient()]),
            engine: engine, prompts: SSHConnectionPrompts(), maxConcurrentFiles: 1)
        model.enqueue([acknowledged, uncertain], profile: profile())
        try await wait("The commit acknowledgement fixture did not start") { await engine.isActive(acknowledged.id) }
        model.cancel(id: acknowledged.id)
        try await wait("An acknowledged commit was incorrectly treated as cancellation") {
            phase(model, acknowledged.id) == .completed && !model.isActive
        }
        try check(model.jobs.first?.resolvedDestination == .remote(try RemotePath("/selected/confirmed-renamed.txt"))
                  && model.completedRevision == 1 && model.isPaused,
                  "The actual completed destination or explicit-resume requirement was lost")
        model.resume()
        try await wait("An uncertain commit did not become a failed, reviewable result") {
            phase(model, uncertain.id) == .failed && !model.isActive
        }
        model.clearFinished()
        let failure = model.jobs.first { $0.id == uncertain.id }?.failure
        try check(failure?.reason == .commitUncertain && failure?.uncertainDestination == .remote(uncertain.remotePath)
                  && failure?.residues.count == 1, "An uncertain commit was hidden or cleared as routine history")
        await model.shutdown()
    }

    private static func verifyConcurrentEnqueueDuringReconnect() async throws {
        let requests = try (0..<3).map { try request("reconnect-\($0)") }
        let selected = profile(), factory = M92QueueFactory([M92QueueClient(), M92QueueClient()])
        let engine = M92QueueEngine([requests[0].id: .gated(1)])
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts())
        model.enqueue([requests[0]], profile: selected)
        try await wait("The first transfer session never became ready") { await engine.isActive(requests[0].id) }
        model.cancel(id: requests[0].id)
        try await wait("The first authenticated connection was not retired") { !model.isActive && model.isPaused }
        await factory.holdNext()
        model.enqueue([requests[1]], profile: selected)
        model.resume()
        try await wait("Replacement authentication did not start") { await factory.isHolding() }
        model.enqueue([requests[2]], profile: selected)
        try check(phase(model, requests[2].id) == .queued, "Adding a file started a duplicate login during reconnect")
        await factory.release()
        try await wait("The replacement connection did not drain the new requests") {
            phase(model, requests[1].id) == .completed && phase(model, requests[2].id) == .completed
        }
        try check(await factory.count() == 2, "A reconnect reused the old budget to open parallel logins")
        await model.shutdown()
    }

    private static func verifyDraining() async throws {
        let first = try request("drain"), second = try request("second"), third = try request("third")
        let queued = try request("queued"), later = try request("later")
        let clients = [M92QueueClient(), M92QueueClient()], factory = M92QueueFactory(clients)
        let engine = M92QueueEngine([first.id: .drainGate, second.id: .gated(2), third.id: .gated(3)])
        let model = SFTPTransfersViewModel(factory: factory, engine: engine, prompts: SSHConnectionPrompts())
        let selectedProfile = profile()
        model.enqueue([first, second, third, queued], profile: selectedProfile)
        try await wait("The close-decision transfers did not fill the slots") { await engine.maximumConcurrent() == 3 }
        let one = Task { await model.cancelAndWait() }
        let two = Task { await model.cancelAndWait() }
        try await wait("A close decision did not wait for owned cleanup") { await engine.isDraining() }
        try check(!model.acceptsNewJobs, "A draining queue still accepted file selections")
        model.enqueue([later], profile: selectedProfile)
        model.resume()
        try check(!model.jobs.contains(where: { $0.id == later.id }) && model.isPaused,
                  "A file selection or resume bypassed the close-decision drain")
        await engine.releaseDrain()
        await one.value; await two.value
        try check(model.acceptsNewJobs && model.hasWarnings && model.jobs.allSatisfy { $0.phase == .cancelled },
                  "A completed drain failed to cancel every active/queued file or lost its warnings")
        try check(!(await engine.recorded()).contains { $0.id == queued.id },
                  "A cancelled pending file started after the batch drain")
        try check(await clients[0].isClosed(), "A completed close-decision drain retained its old connection")
        model.enqueue([later], profile: selectedProfile)
        model.resume()
        try await wait("Keeping a warning-bearing tab could not start a new explicit transfer") { phase(model, later.id) == .completed }
        try check(model.hasWarnings, "A fresh transfer silently discarded a previous cleanup warning")
        await model.shutdown()
    }

    private static func verifyPromptCancellation() async throws {
        let prompts = SSHConnectionPrompts(), factory = M92QueueFactory([M92QueueClient(), M92QueueClient()], prompts: prompts)
        let model = SFTPTransfersViewModel(factory: factory, engine: M92QueueEngine(), prompts: prompts, maxConcurrentFiles: 1)
        let first = try request("password-cancel"), next = try request("password-next")
        model.enqueue([first, next], profile: profile())
        try await wait("The transfer's independent password request was missing") { prompts.passwordRequest != nil }
        let old = prompts.passwordRequest!.id
        model.cancel(id: first.id)
        prompts.answerPassword(id: old, bytes: Data("synthetic-stale".utf8))
        try await wait("Password cancellation did not finish") { phase(model, first.id) == .cancelled && !model.isActive }
        model.resume()
        try await wait("The resumed password request was missing") { prompts.passwordRequest != nil }
        let current = prompts.passwordRequest!.id
        prompts.answerPassword(id: old, bytes: Data("synthetic-stale".utf8))
        try check(prompts.passwordRequest?.id == current, "An old password answer satisfied a new transfer connection")
        prompts.answerPassword(id: current, bytes: Data("synthetic-current".utf8))
        try await wait("The current password decision did not finish the resumed transfer") { phase(model, next.id) == .completed }
        await model.shutdown()
    }

    private static func verifyOwnerCleanup() async throws {
        let request = try request("drop-conflict"), peer = M92QueueClient(), prompts = SSHConnectionPrompts()
        var model: SFTPTransfersViewModel? = SFTPTransfersViewModel(factory: M92QueueFactory([peer]),
            engine: M92QueueEngine([request.id: .conflict(true)]), prompts: prompts)
        let weakModel = M92WeakTransfers(model)
        model?.enqueue([request], profile: profile())
        try await wait("The drop-owner conflict did not suspend") { model?.conflict != nil }
        model = nil
        try await wait("A suspended conflict retained its queue owner") { weakModel.value == nil }
        try await wait("Dropping the queue failed to close its own client") { await peer.isClosed() }
    }

    private static func verifyLimits() async throws {
        let factory = M92QueueFactory([M92QueueClient()])
        let model = SFTPTransfersViewModel(factory: factory, engine: M92QueueEngine(), prompts: SSHConnectionPrompts())
        model.cancelAll()
        let selectedProfile = profile()
        let requests = try (0..<101).map { try request("limit-\($0)") }
        model.enqueue(requests, profile: selectedProfile)
        try check(model.jobs.isEmpty && model.enqueueError == .queueLimit, "An oversized batch was partially accepted")
        model.dismissEnqueueError()
        model.enqueue(Array(requests.prefix(100)), profile: selectedProfile)
        try check(model.jobs.count == 100 && model.enqueueError == nil, "The documented queue limit was not accepted")
        model.enqueue([requests[100]], profile: selectedProfile)
        try check(model.jobs.count == 100 && model.enqueueError == .queueLimit, "Queue capacity was exceeded")
        model.cancel(id: requests[0].id)
        model.enqueue([requests[100]], profile: selectedProfile)
        try check(model.jobs.count == 100 && model.enqueueError == nil, "Clean canceled history was not pruned before admission")
        model.enqueue([requests[1]], profile: selectedProfile)
        try check(model.enqueueError == .invalidPath, "A duplicate job identity was accepted")
        try check(await factory.count() == 0, "A paused queue authenticated before explicit resume")
        await model.shutdown()
    }

    private static func verifyTabCloseDecisions() async throws {
        let clean = try request("tab-clean"), warning = try request("tab-warning"), later = try request("tab-later")
        let factory = M92QueueTabFactory([[clean.id: .conflict(true)], [warning.id: .cooperativeCancel]])
        let tabs = TerminalTabsViewModel(factory: factory)
        let firstProfile = profile("first"), secondProfile = profile("second")
        let first = tabs.open(profile: firstProfile, settings: .defaults)
        let second = tabs.open(profile: secondProfile, settings: .defaults)
        let firstRecord = factory.records[0], secondRecord = factory.records[1]
        firstRecord.queue.enqueue([clean], profile: firstProfile)
        secondRecord.queue.enqueue([warning], profile: secondProfile)
        try await wait("Tab-close fixtures did not start their independent transfers") {
            let otherActive = await secondRecord.engine.isActive(warning.id)
            return firstRecord.queue.conflict != nil && otherActive
        }
        tabs.close(id: first)
        try check(tabs.transferCloseRequestID == first && tabs.tabs.count == 2
                  && firstRecord.queue.conflict != nil && !firstRecord.queue.isPaused,
                  "Requesting a tab close canceled work before user confirmation")
        tabs.dismissTransferClose()
        tabs.confirmTransferClose(id: first)
        try await wait("Confirmed clean cancellation did not close only its tab") { tabs.tabs.map(\.id) == [second] }
        let firstClosed = await firstRecord.peers[0].isClosed()
        let secondClosed = await secondRecord.peers[0].isClosed()
        let otherActive = await secondRecord.engine.isActive(warning.id)
        try check(firstClosed && !secondClosed && otherActive && secondRecord.session.controller.profile != nil,
                  "Closing one transfer tab affected another terminal or transfer")
        tabs.close(id: second)
        try check(tabs.transferCloseRequestID == second, "An active warning-producing transfer bypassed its close confirmation")
        tabs.dismissTransferClose()
        tabs.confirmTransferClose(id: second)
        try await wait("A cleanup warning was silently discarded during tab close") {
            tabs.transferWarningCloseID == second && secondRecord.queue.hasWarnings
        }
        try check(tabs.tabs.map(\.id) == [second] && secondRecord.queue.acceptsNewJobs,
                  "A warning-bearing tab was removed or its queue permanently closed")
        tabs.dismissWarningClose()
        secondRecord.queue.enqueue([later], profile: secondProfile)
        secondRecord.queue.resume()
        try await wait("Keeping the warning tab could not run a new explicit transfer") { phase(secondRecord.queue, later.id) == .completed }
        tabs.close(id: second)
        try check(tabs.transferWarningCloseID == second && tabs.tabs.count == 1,
                  "Closing an idle tab silently lost an existing warning")
        tabs.dismissWarningClose()
        tabs.discardTransferRecordAndClose(id: second)
        try await wait("Explicit warning-record discard did not close its own tab") {
            let peerClosed = await secondRecord.peers[1].isClosed()
            return tabs.tabs.isEmpty && peerClosed && secondRecord.session.controller.profile == nil
        }

        let allRequest = try request("close-all")
        let allFactory = M92QueueTabFactory([[allRequest.id: .conflict(true)]])
        let allTabs = TerminalTabsViewModel(factory: allFactory)
        _ = allTabs.open(profile: firstProfile, settings: .defaults)
        let allRecord = allFactory.records[0]
        allRecord.queue.enqueue([allRequest], profile: firstProfile)
        try await wait("The close-all transfer fixture did not request a decision") { allRecord.queue.conflict != nil }
        allTabs.closeAll()
        try await wait("Window teardown failed to retire its active transfer and authentication decision") {
            let peerClosed = await allRecord.peers[0].isClosed()
            return allTabs.tabs.isEmpty && peerClosed && allRecord.queue.conflict == nil && !allRecord.queue.hasUnfinished
        }
    }

    private static func wait(_ message: String, seconds: Int = 5, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw M92QueueFailure(description: message) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private static func check(_ value: Bool, _ message: String) throws {
        if !value { throw M92QueueFailure(description: message) }
    }
}
