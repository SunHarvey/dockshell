import DockShellDomain
import Foundation

/// One queue item owns one depth-first walk. Only directory listings on the current
/// branch are retained; every regular file goes through the ordinary staged transfer.
actor SFTPDirectoryTransfer {
    private let localFiles: any SFTPTransferLocalFiles
    private let client: any SFTPClient
    private let cancellation: SFTPTransferCancellation
    private let report: @Sendable (SFTPTransferProgress) async -> Void
    private var destination: SFTPTransferLocation?
    private var completedFiles = 0
    private var skippedItems = 0
    private var transferredBytes: UInt64 = 0
    private var activeFiles: [UUID: (name: String, bytes: UInt64)] = [:]
    private var pendingProgress: SFTPTransferProgress?
    private var reporting = false
    private var outstanding = 0
    private var maximumFiles = 1
    private var maximumHandles = 1
    private var failures: [SFTPTransferFailure] = []
    private var listingBytes = 0

    init(localFiles: any SFTPTransferLocalFiles, client: any SFTPClient, cancellation: SFTPTransferCancellation,
         progress: @escaping @Sendable (SFTPTransferProgress) async -> Void) {
        self.localFiles = localFiles
        self.client = client
        self.cancellation = cancellation
        self.report = progress
    }

    func run(_ request: SFTPTransferRequest) async throws -> SFTPTransferOutcome {
        let remote = request.remotePath
        guard remote.bytes.first == 47, remote.bytes.last != 47,
              remote.bytes.split(separator: 47).allSatisfy({ $0 != Data([46]) && $0 != Data([46, 46]) }) else {
            throw SFTPTransferFailure(.invalidPath)
        }
        maximumHandles = max(1, await client.capabilities.maximumOpenHandles)
        maximumFiles = min(SFTPTransferLimits.concurrentFiles, maximumHandles)
        await publish()
        await withTaskGroup(of: Void.self) { group in
            do {
                try await walk(local: request.localURL, remote: remote, direction: request.direction, depth: 0, group: &group)
            } catch {
                await remember(error)
            }
            // Let already admitted files complete or cooperatively clean up. Hard
            // cancellation of an SFTP request can tear down the shared connection.
        }
        if !failures.isEmpty {
            let reason = failures.contains(where: { $0.reason == .commitUncertain }) ? .commitUncertain
                : failures.first(where: { $0.reason != .cancelled })?.reason ?? .cancelled
            throw SFTPTransferFailure(reason, residues: failures.flatMap(\.residues), partialDirectory: destination,
                                      uncertainDestinations: failures.flatMap(\.uncertainDestinations))
        }
        guard let destination else { throw SFTPTransferFailure(.invalidPath) }
        await publish(stage: .committing)
        return .completedAt(destination)
    }

    private func remember(_ error: any Error) async {
        if let child = error as? SFTPTransferFailure { failures.append(child); return }
        let reason: SFTPTransferError
        if await cancellation.isCancelled() || Task.isCancelled { reason = .cancelled }
        else if let value = error as? SFTPTransferError { reason = value }
        else if let value = error as? SFTPError { reason = .remote(value) }
        else { reason = .localIO }
        failures.append(SFTPTransferFailure(reason))
    }

    private enum Kind { case file, directory, other }
    private struct Entry {
        let remoteName: Data
        let localName: String
        let kind: Kind
    }

    private func walk(local: URL, remote: RemotePath, direction: SFTPTransferDirection, depth: Int,
                      group: inout TaskGroup<Void>) async throws {
        try await checkCancellation()
        guard depth < 128 else { throw SFTPError.directoryLimit }
        let entries: [Entry]
        let directory: URL
        switch direction {
        case .upload:
            entries = try await localFiles.listDirectory(local).map { item in
                let kind: Kind = switch item.kind {
                case .directory: .directory
                case .file: .file
                case .other: .other
                }
                return Entry(remoteName: Data(item.name.utf8), localName: item.name, kind: kind)
            }
            directory = local
        case .download:
            // READDIR holds its own handle, even on a peer allowing a single open file.
            try await waitForSlot(limit: maximumHandles, group: &group)
            try await requireRemoteDirectory(remote)
            entries = try await downloadEntries(in: remote)
            // A newly claimed directory also disambiguates case or Unicode
            // collisions on the target volume. Never merge downloaded trees.
            try await checkCancellation()
            directory = try await localFiles.createDirectory(local, numbered: true)
            if depth == 0 { destination = .local(directory) }
        }
        guard entries.count <= 10_000 else { throw SFTPError.directoryLimit }
        let cost = entries.reduce(0) { $0 + $1.remoteName.count + $1.localName.utf8.count + 96 }
        guard cost <= 32 * 1024 * 1024 - listingBytes else { throw SFTPError.directoryLimit }
        listingBytes += cost
        defer { listingBytes -= cost }

        if direction == .upload {
            try await ensureUploadDirectory(remote)
            if depth == 0 { destination = .remote(remote) }
        }
        for entry in entries {
            try await checkCancellation()
            try Self.validateName(entry.remoteName)
            let child = try remote.appending(bytes: entry.remoteName)
            let localChild = directory.appendingPathComponent(entry.localName, isDirectory: entry.kind == .directory)
            switch entry.kind {
            case .directory:
                try await walk(local: localChild, remote: child, direction: direction, depth: depth + 1, group: &group)
            case .file:
                try await waitForSlot(limit: maximumFiles, group: &group)
                let leaf = SFTPTransferRequest(direction: direction, localURL: localChild, remotePath: child)
                let name = SFTPBrowserText.display(entry.remoteName)
                outstanding += 1
                group.addTask { await self.transfer(leaf, parent: remote, name: name) }
            case .other: skippedItems += 1
            }
        }
        try await checkCancellation()
    }

    private func downloadEntries(in directory: RemotePath) async throws -> [Entry] {
        let listing = try await client.listDirectory(directory, maximumEntries: 10_000)
        guard listing.count <= 10_000 else { throw SFTPError.directoryLimit }
        var entries: [Entry] = []
        var seen = Set<Data>()
        for item in listing {
            try await checkCancellation()
            if item.name == Data([46]) || item.name == Data([46, 46]) { continue }
            try Self.validateName(item.name)
            guard seen.insert(item.name).inserted else { throw SFTPTransferError.sourceChanged }
            var mode = item.attributes.permissions
            if mode == nil || mode.map({ $0 & 0o170000 }) == 0 {
                let child = try directory.appending(bytes: item.name)
                mode = try await client.attributes(of: child, followSymbolicLinks: false).permissions
            }
            let kind: Kind = switch mode.map({ $0 & 0o170000 }) {
            case 0o100000: .file
            case 0o040000: .directory
            default: .other
            }
            entries.append(Entry(remoteName: item.name, localName: SFTPBrowserText.downloadName(item.name), kind: kind))
        }
        return entries
    }

    private func waitForSlot(limit: Int, group: inout TaskGroup<Void>) async throws {
        if outstanding >= limit {
            await group.next(isolation: self)
            outstanding -= 1
        }
        try await checkCancellation()
    }

    private func transfer(_ leaf: SFTPTransferRequest, parent: RemotePath, name: String) async {
        do {
            try await checkCancellation()
            // Recheck the actual parent immediately before opening this file.
            try await verifyRemotePath(parent)
            activeFiles[leaf.id] = (name, 0)
            _ = try await SFTPFileTransferEngine(localFiles: localFiles).transferFile(
                leaf, client: client, cancellation: cancellation
            ) { value in
                await self.fileProgress(value, id: leaf.id)
            }
            completedFiles += 1
        } catch {
            await remember(error)
        }
        activeFiles[leaf.id] = nil
        await publish()
    }

    private func fileProgress(_ value: SFTPTransferProgress, id: UUID) async {
        guard let file = activeFiles[id], value.bytes >= file.bytes else { return }
        let (total, overflow) = transferredBytes.addingReportingOverflow(value.bytes - file.bytes)
        transferredBytes = overflow ? .max : total
        activeFiles[id] = (file.name, value.bytes)
        await publish(name: file.name, stage: activeFiles.count > 1 ? .transferring : value.stage)
    }

    // Snapshot delivery is serial even when several files report a completed chunk together.
    private func publish(name: String? = nil, stage: SFTPTransferStage = .transferring) async {
        pendingProgress = SFTPTransferProgress(bytes: transferredBytes, totalBytes: 0, stage: stage,
            completedFiles: completedFiles, currentFile: name ?? activeFiles.values.first?.name,
            skippedItems: skippedItems, activeFileCount: activeFiles.count)
        guard !reporting else { return }
        reporting = true
        while let snapshot = pendingProgress {
            pendingProgress = nil
            await report(snapshot)
        }
        reporting = false
    }

    private static func validateName(_ name: Data) throws {
        guard !name.isEmpty, !name.contains(0), !name.contains(47),
              name != Data([46]), name != Data([46, 46]) else { throw SFTPTransferError.invalidPath }
    }

    private func verifyRemotePath(_ path: RemotePath) async throws {
        guard try await client.canonicalPath(path) == path else { throw SFTPTransferError.destinationChanged }
    }

    private func requireRemoteDirectory(_ path: RemotePath) async throws {
        let attributes = try await client.attributes(of: path, followSymbolicLinks: false)
        guard attributes.permissions.map({ $0 & 0o170000 }) == 0o040000 else {
            throw SFTPTransferError.unsupportedFile
        }
        try await verifyRemotePath(path)
    }

    private func ensureUploadDirectory(_ path: RemotePath) async throws {
        try await checkCancellation()
        do { try await requireRemoteDirectory(path); return }
        catch SFTPError.status(2) { }
        // Browser selections already contain their canonical parent. If it
        // was replaced by a symlink while queued, never create below its new target.
        guard let slash = path.bytes.lastIndex(of: 47) else { throw SFTPTransferError.invalidPath }
        let parent = try RemotePath(bytes: slash == 0 ? Data([47]) : Data(path.bytes[..<slash]))
        try await verifyRemotePath(parent)
        try await checkCancellation()
        do { try await client.createDirectory(path, permissions: 0o700) }
        catch SFTPError.status(let status) {
            // Another client may have created the same directory after LSTAT.
            do { try await requireRemoteDirectory(path); return }
            catch SFTPError.status(2) { throw SFTPError.status(status) }
        } catch {
            // The connection may have disappeared after the server processed MKDIR.
            throw SFTPTransferFailure(.commitUncertain, uncertainDestination: .remote(path))
        }
        try await requireRemoteDirectory(path)
    }

    private func checkCancellation() async throws {
        if let failure = failures.first { throw failure.reason }
        try Task.checkCancellation()
        try await cancellation.check()
    }
}
