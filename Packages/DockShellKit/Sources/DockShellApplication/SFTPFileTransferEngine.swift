import DockShellDomain
import Foundation

/// File transfers with a bounded sliding window, acknowledged progress and
/// same-directory staging. Final targets are changed only at the commit step.
public struct SFTPFileTransferEngine: SFTPResumableFileTransferring {
    private let localFiles: any SFTPTransferLocalFiles
    public init(localFiles: any SFTPTransferLocalFiles) { self.localFiles = localFiles }

    public func perform(_ request: SFTPTransferRequest, client: any SFTPClient,
                        cancellation: SFTPTransferCancellation,
                        progress: @escaping @Sendable (SFTPTransferProgress) async -> Void,
                        resolveConflict _: @escaping @Sendable (SFTPTransferConflict) async throws -> SFTPTransferDecision
    ) async throws -> SFTPTransferOutcome {
        guard request.remotePath.bytes.first == 47, request.localURL.isFileURL,
              request.localURL.path.hasPrefix("/") else { throw SFTPTransferFailure(.invalidPath) }
        if request.isDirectory {
            try await check(cancellation)
            let scoped = try await localFiles.folderScope(for: request.localURL)
            let folder = SFTPDirectoryTransfer(localFiles: scoped, client: client, cancellation: cancellation,
                                               progress: progress)
            return try await folder.run(request)
        }
        return try await transferFile(request, client: client, cancellation: cancellation, progress: progress)
    }

    public func performResumable(_ request: SFTPTransferRequest, checkpoint: SFTPTransferCheckpoint?,
                                 client: any SFTPClient, cancellation: SFTPTransferCancellation,
                                 progress: @escaping @Sendable (SFTPTransferProgress) async -> Void
    ) async throws -> SFTPTransferOutcome {
        guard !request.isDirectory, request.remotePath.bytes.first == 47, request.localURL.isFileURL,
              request.localURL.path.hasPrefix("/") else { throw SFTPTransferFailure(.invalidPath) }
        let state = checkpoint ?? SFTPTransferCheckpoint(request: request)
        guard state.requestID == request.id, state.request.direction == request.direction,
              state.request.localURL == request.localURL, state.request.remotePath == request.remotePath,
              state.confirmedBytes <= state.totalBytes else { throw SFTPTransferFailure(.invalidPath) }
        return try await transferFile(request, client: client, cancellation: cancellation,
                                      checkpoint: state, progress: progress)
    }

    func transferFile(_ request: SFTPTransferRequest, client: any SFTPClient, cancellation: SFTPTransferCancellation,
                      checkpoint: SFTPTransferCheckpoint? = nil,
                      progress: @escaping @Sendable (SFTPTransferProgress) async -> Void) async throws -> SFTPTransferOutcome {
        switch request.direction {
        case .upload:
            return try await upload(request, client: client, cancellation: cancellation, checkpoint: checkpoint, progress: progress)
        case .download:
            return try await download(request, client: client, cancellation: cancellation, checkpoint: checkpoint, progress: progress)
        }
    }

    private func upload(_ request: SFTPTransferRequest, client: any SFTPClient,
                        cancellation: SFTPTransferCancellation, checkpoint: SFTPTransferCheckpoint?,
                        progress: @escaping @Sendable (SFTPTransferProgress) async -> Void
    ) async throws -> SFTPTransferOutcome {
        let source: any SFTPTransferSource
        do { source = try await localFiles.openSource(request.localURL) }
        catch {
            guard let checkpoint else { throw error }
            let residues = await discard(checkpoint, client: client)
            throw SFTPTransferFailure(sanitized(error), residues: residues)
        }
        var temporary: RemotePath?
        var ownsTemporary = false
        var handle: SFTPHandle?
        var commitStarted = false
        let destination = request.remotePath
        var snapshot: SFTPTransferLocalMetadata?
        var maximumStagedSize: UInt64 = 0
        let start = checkpoint?.confirmedBytes ?? 0
        var total: UInt64 = 0, completed = start, contiguous = start
        do {
            try await check(cancellation)
            let original = try await source.metadata()
            snapshot = original
            guard original.isRegular else { throw SFTPTransferError.unsupportedFile }
            total = original.size
            let capabilities = await client.capabilities
            try await validateUploadTarget(destination, client: client, canReplace: capabilities.supportsAtomicRename)
            try await check(cancellation)
            let temp: RemotePath
            let opened: SFTPHandle
            if let checkpoint, case .upload(let savedPath, let savedSource, let previousMaximum, _) = checkpoint.storage {
                guard original == savedSource else { throw SFTPTransferError.sourceChanged }
                temp = savedPath
                opened = try await openUploadCheckpoint(checkpoint, path: temp, client: client, writable: true)
                handle = opened
                maximumStagedSize = previousMaximum
                ownsTemporary = true
                temporary = temp
                try await source.seek(to: start)
            } else {
                let parent = try parent(of: destination)
                temp = try parent.appending(".dockshell-upload-" + UUID().uuidString + ".part")
                temporary = temp
                do { opened = try await client.openFile(temp, options: .exclusiveCreate, permissions: 0o600) }
                catch {
                    // If OPEN may have succeeded, retain its path for manual inspection.
                    if isDefiniteRemoteFailure(error) { temporary = nil }
                    throw error
                }
                ownsTemporary = true
                handle = opened
            }
            let chunk = min(32_768, capabilities.maximumWriteBytes)
            guard chunk > 0 else { throw SFTPTransferError.remote(.invalidPacket) }
            await progress(SFTPTransferProgress(bytes: start, totalBytes: total))
            try await transferChunks(start: start, total: total, chunkSize: chunk, cancellation: cancellation) { group, offset, amount in
                guard let bytes = try await source.read(maxBytes: amount), !bytes.isEmpty,
                      bytes.count <= amount else { throw SFTPTransferError.sourceChanged }
                try await check(cancellation)
                group.addTask {
                    try await client.write(opened, offset: offset, data: bytes)
                    return offset..<(offset + UInt64(bytes.count))
                }
                maximumStagedSize = max(maximumStagedSize, offset + UInt64(bytes.count))
                return bytes.count
            } acknowledged: { bytes, confirmed in
                contiguous = confirmed
                completed += bytes
                await progress(SFTPTransferProgress(bytes: completed, totalBytes: total))
            }
            try await check(cancellation)
            guard try await source.read(maxBytes: 1) == nil, try await source.metadata() == original else {
                throw SFTPTransferError.sourceChanged
            }
            let remote = try await client.attributes(of: opened)
            guard remote.size == total, regular(remote) else { throw SFTPTransferError.sourceChanged }
            try await client.closeHandle(opened); handle = nil
            try await check(cancellation)
            try await validateUploadTarget(destination, client: client, canReplace: capabilities.supportsAtomicRename)
            try await check(cancellation)
            await progress(SFTPTransferProgress(bytes: total, totalBytes: total, stage: .committing))
            try await check(cancellation)
            commitStarted = true
            // Use atomic replacement even for a currently absent target, so a
            // same-name file appearing after validation follows the same policy.
            try await client.rename(temp, to: destination, replaceExisting: capabilities.supportsAtomicRename)
            temporary = nil
            await source.close()
            return .completedAt(.remote(destination))
        } catch {
            let uncertain = commitStarted && !isDefiniteRemoteFailure(error)
            var reason = sanitized(error)
            var residues: [SFTPTransferLocation] = []
            let interruption = await suspensionReason(error, cancellation: cancellation)
            var stageInfo: SFTPFileAttributes?
            if !commitStarted, interruption == false, ownsTemporary, let temporary {
                if let handle { stageInfo = try? await client.attributes(of: handle) }
                else { stageInfo = try? await client.attributes(of: temporary, followSymbolicLinks: false) }
            }
            if let handle { try? await client.closeHandle(handle) }
            if !commitStarted, let checkpoint, let disconnected = interruption {
                if ownsTemporary, let temporary, let snapshot {
                    do {
                        if contiguous == 0 {
                            // No acknowledged prefix exists to identify this partial file on
                            // another connection. Only reclaim a verified, still-empty new stage.
                            guard !disconnected, let stageInfo, stageInfo.size == 0, regular(stageInfo),
                                  let named = try await remoteAttributes(temporary, client: client),
                                  sameStage(named, stageInfo) else {
                                ownsTemporary = false
                                throw SFTPTransferError.destinationChanged
                            }
                            try await client.removeFile(temporary)
                            await source.close()
                            throw SFTPTransferSuspended(checkpoint: SFTPTransferCheckpoint(request: request), disconnected: false)
                        }
                        guard try await source.metadata() == snapshot else { throw SFTPTransferError.sourceChanged }
                        let samples = try await Self.samples(through: contiguous) { offset, count in
                            try await source.seek(to: offset)
                            return try await Self.readExactly(count) { try await source.read(maxBytes: $0) }
                        }
                        guard try await source.metadata() == snapshot else { throw SFTPTransferError.sourceChanged }
                        try await checkCancellationOnly(cancellation)
                        let storage = SFTPTransferCheckpoint.Storage.upload(temporary, snapshot,
                                                                          maximumStagedSize: maximumStagedSize, stage: stageInfo)
                        let saved = SFTPTransferCheckpoint(request: request, confirmedBytes: contiguous, totalBytes: total,
                                                         storage: storage, samples: samples)
                        await source.close()
                        throw SFTPTransferSuspended(checkpoint: saved, disconnected: disconnected)
                    } catch let suspension as SFTPTransferSuspended { throw suspension }
                    catch { reason = sanitized(error) }
                } else if temporary == nil {
                    await source.close()
                    throw SFTPTransferSuspended(checkpoint: checkpoint, disconnected: disconnected)
                }
            }
            await source.close()
            if temporary == nil, let checkpoint, case .upload = checkpoint.storage {
                if reason == .destinationChanged { residues = checkpoint.location.map { [$0] } ?? [] }
                else { residues = await discard(checkpoint, client: client) }
            }
            if let temporary {
                await progress(SFTPTransferProgress(bytes: completed, totalBytes: total, stage: .cleaning))
                if uncertain || !ownsTemporary { residues.append(.remote(temporary)) }
                else {
                    do { try await client.removeFile(temporary) }
                    catch SFTPError.status(2) { }
                    catch { residues.append(.remote(temporary)) }
                }
            }
            let wasCancelled = await cancellation.isCancelled() || Task.isCancelled
            if uncertain { reason = .commitUncertain } else if wasCancelled { reason = .cancelled }
            throw SFTPTransferFailure(reason, residues: residues,
                uncertainDestination: uncertain ? .remote(destination) : nil)
        }
    }

    private func download(_ request: SFTPTransferRequest, client: any SFTPClient,
                          cancellation: SFTPTransferCancellation, checkpoint: SFTPTransferCheckpoint?,
                          progress: @escaping @Sendable (SFTPTransferProgress) async -> Void
    ) async throws -> SFTPTransferOutcome {
        var destination: (any SFTPTransferDestination)?
        var snapshot: SFTPFileAttributes?
        var handle: SFTPHandle?
        let start = checkpoint?.confirmedBytes ?? 0
        var total: UInt64 = 0, completed = start, contiguous = start
        do {
            try await check(cancellation)
            let pathInfo = try await client.attributes(of: request.remotePath, followSymbolicLinks: false)
            guard regular(pathInfo) else { throw SFTPTransferError.unsupportedFile }
            let opened = try await client.openFile(request.remotePath, options: .read, permissions: 0)
            handle = opened
            let original = try await client.attributes(of: opened)
            snapshot = original
            guard regular(original), let size = original.size, size <= UInt64(Int64.max) else {
                throw SFTPTransferError.unsupportedFile
            }
            total = size
            try await check(cancellation)
            let local: any SFTPTransferDestination
            var nextCopy = 0
            if let checkpoint, case .download(let saved, _, let stage, let savedSource) = checkpoint.storage {
                guard original.size == savedSource.size, original.modificationTime == savedSource.modificationTime,
                      original.permissions == savedSource.permissions else { throw SFTPTransferError.sourceChanged }
                try await verifySamples(checkpoint.samples, handle: opened, client: client, mismatch: .sourceChanged)
                try await saved.validateResume(at: start, expected: stage)
                local = saved
                destination = saved
            } else {
                local = try await localFiles.prepareDestination(request.localURL)
                destination = local
                try await selectDownloadName(local, originalName: request.localURL.lastPathComponent,
                                             nextCopy: &nextCopy, cancellation: cancellation)
            }
            let capabilities = await client.capabilities
            let chunk = min(32_768, capabilities.maximumReadBytes)
            guard chunk > 0 else { throw SFTPTransferError.remote(.invalidPacket) }
            await progress(SFTPTransferProgress(bytes: start, totalBytes: total))
            try await transferChunks(start: start, total: total, chunkSize: chunk, cancellation: cancellation) { group, offset, count in
                group.addTask {
                    var at = offset
                    let end = offset + UInt64(count)
                    while at < end {
                        try await check(cancellation)
                        guard let bytes = try await client.read(opened, offset: at, maximumBytes: Int(end - at)),
                              !bytes.isEmpty, UInt64(bytes.count) <= end - at else {
                            throw SFTPTransferError.sourceChanged
                        }
                        try await local.write(bytes, offset: at)
                        at += UInt64(bytes.count)
                    }
                    return offset..<end
                }
                return count
            } acknowledged: { bytes, confirmed in
                contiguous = confirmed
                completed += bytes
                await progress(SFTPTransferProgress(bytes: completed, totalBytes: total))
            }
            try await check(cancellation)
            guard try await client.read(opened, offset: total, maximumBytes: 1) == nil else { throw SFTPTransferError.sourceChanged }
            let final = try await client.attributes(of: opened)
            // Reading can legitimately update atime. Size and mtime describe
            // content stability; v3 cannot provide an atomic source snapshot.
            guard final.size == original.size, final.modificationTime == original.modificationTime,
                  regular(final) else { throw SFTPTransferError.sourceChanged }
            try await client.closeHandle(opened); handle = nil
            try await check(cancellation)
            await progress(SFTPTransferProgress(bytes: total, totalBytes: total, stage: .committing))
            try await check(cancellation)
            while true {
                try await check(cancellation)
                do { try await local.commit(replacing: nil); break }
                catch SFTPTransferError.destinationExists {
                    // A different process may claim the name after inspection.
                    // Keep our completed staging data and claim the next name.
                    try await selectDownloadName(local, originalName: request.localURL.lastPathComponent,
                                                 nextCopy: &nextCopy, cancellation: cancellation)
                }
            }
            guard await local.discard() else { throw SFTPTransferError.localIO }
            return .completedAt(.local(await local.currentURL()))
        } catch {
            if let handle { try? await client.closeHandle(handle) }
            var reason = sanitized(error)
            var residues = (error as? SFTPTransferFailure)?.residues ?? []
            if let checkpoint, let disconnected = await suspensionReason(error, cancellation: cancellation) {
                if let destination, let snapshot {
                    do {
                        let samples = try await Self.samples(through: contiguous) { offset, count in
                            try await destination.readForResume(offset: offset, maximumBytes: count)
                        }
                        let stage = try await destination.suspend(at: contiguous)
                        try await checkCancellationOnly(cancellation)
                        let storage = SFTPTransferCheckpoint.Storage.download(destination, await destination.temporaryURL(), stage, snapshot)
                        let saved = SFTPTransferCheckpoint(request: request, confirmedBytes: contiguous, totalBytes: total,
                                                         storage: storage, samples: samples)
                        throw SFTPTransferSuspended(checkpoint: saved, disconnected: disconnected)
                    } catch let suspension as SFTPTransferSuspended { throw suspension }
                    catch { reason = sanitized(error) }
                } else {
                    throw SFTPTransferSuspended(checkpoint: checkpoint, disconnected: disconnected)
                }
            }
            if destination == nil, let checkpoint { residues += await discard(checkpoint, client: client) }

            if let destination {
                await progress(SFTPTransferProgress(bytes: completed, totalBytes: total, stage: .cleaning))
                if !(await destination.discard()) { residues.append(.local(await destination.temporaryURL())) }
            }
            let wasCancelled = await cancellation.isCancelled() || Task.isCancelled
            if wasCancelled { reason = .cancelled }
            throw SFTPTransferFailure(reason, residues: Array(Set(residues)))
        }
    }

    /// Schedule ranges in file order and refill on any completion. Upload ranges
    /// may be shorter than requested when the local source returns a short read.
    private func transferChunks(start: UInt64, total: UInt64, chunkSize: Int, cancellation: SFTPTransferCancellation,
                                enqueue: (inout ThrowingTaskGroup<Range<UInt64>, any Error>, UInt64, Int) async throws -> Int,
                                acknowledged: (UInt64, UInt64) async -> Void) async throws {
        try await withThrowingTaskGroup(of: Range<UInt64>.self) { group in
            var offset = start
            // The earliest outstanding offset bounds the continuous prefix. Keeping
            // only unfinished ranges stays bounded even if the first ACK stalls.
            var outstanding = Set<UInt64>()
            func acknowledge(_ range: Range<UInt64>) async {
                outstanding.remove(range.lowerBound)
                await acknowledged(range.upperBound - range.lowerBound, outstanding.min() ?? offset)
            }
            do {
                while true {
                    if offset < total && outstanding.count < SFTPTransferLimits.requestsPerFile {
                        try await check(cancellation)
                        let count = Int(min(UInt64(chunkSize), total - offset))
                        let scheduled = try await enqueue(&group, offset, count)
                        outstanding.insert(offset)
                        offset += UInt64(scheduled)
                    } else {
                        guard let range = try await group.next() else { break }
                        await acknowledge(range)
                    }
                }
            } catch {
                // Cancelling a live RPC would close the connection shared with other files.
                while let result = await group.nextResult() {
                    if case .success(let range) = result { await acknowledge(range) }
                }
                throw error
            }
        }
    }

    private func selectDownloadName(_ destination: any SFTPTransferDestination, originalName: String,
                                    nextCopy: inout Int, cancellation: SFTPTransferCancellation) async throws {
        while nextCopy < 10_000 {
            try await check(cancellation)
            let name = nextCopy == 0 ? originalName : numberedName(originalName, number: nextCopy)
            nextCopy += 1
            try await destination.selectName(name)
            if try await destination.inspect() == nil { return }
        }
        throw SFTPTransferError.destinationChanged
    }

    /// Preserve the last extension and whole Unicode characters within NAME_MAX.
    /// Every retry derives from the original name, never from an earlier copy.
    private func numberedName(_ name: String, number: Int) -> String {
        var stem = name, ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex, dot != name.index(before: name.endIndex) {
            stem = String(name[..<dot]); ext = String(name[name.index(after: dot)...])
        }
        let suffix = " (" + String(number) + ")"
        ext = utf8Prefix(ext, maximum: max(0, 255 - suffix.utf8.count - 33))
        let ending = ext.isEmpty ? "" : "." + ext
        let budget = 255 - suffix.utf8.count - ending.utf8.count
        let prefix = utf8Prefix(stem, maximum: budget)
        return (prefix.isEmpty ? "download" : prefix) + suffix + ending
    }

    private func utf8Prefix(_ string: String, maximum: Int) -> String {
        var result = "", length = 0
        for character in string {
            let next = String(character)
            guard length + next.utf8.count <= maximum else { break }
            result += next; length += next.utf8.count
        }
        return result
    }

    private func validateUploadTarget(_ path: RemotePath, client: any SFTPClient, canReplace: Bool) async throws {
        guard let existing = try await remoteAttributes(path, client: client) else { return }
        guard regular(existing) else { throw SFTPTransferError.unsupportedFile }
        guard canReplace else { throw SFTPTransferError.remote(.unsupportedOperation) }
    }

    private func remoteAttributes(_ path: RemotePath, client: any SFTPClient) async throws -> SFTPFileAttributes? {
        do { return try await client.attributes(of: path, followSymbolicLinks: false) }
        catch SFTPError.status(2) { return nil }
    }
    private func parent(of path: RemotePath) throws -> RemotePath {
        guard let last = path.bytes.lastIndex(of: 47), last < path.bytes.count - 1 else { throw SFTPTransferError.invalidPath }
        let component = Data(path.bytes[(last + 1)...])
        guard component != Data(".".utf8), component != Data("..".utf8) else { throw SFTPTransferError.invalidPath }
        return try RemotePath(bytes: last == 0 ? Data([47]) : Data(path.bytes[..<last]))
    }
    private func regular(_ attrs: SFTPFileAttributes) -> Bool { attrs.permissions.map { $0 & 0o170000 == 0o100000 } ?? false }
    private func check(_ token: SFTPTransferCancellation) async throws { try Task.checkCancellation(); try await token.check() }
    private func isDefiniteRemoteFailure(_ error: any Error) -> Bool {
        if let value = error as? SFTPError, case .status = value { return true }; return false
    }
    private func sanitized(_ error: any Error) -> SFTPTransferError {
        if let failure = error as? SFTPTransferFailure { return failure.reason }
        if let value = error as? SFTPTransferError { return value }
        if let value = error as? SFTPError { return .remote(value) }
        if error is CancellationError { return .cancelled }
        return .localIO
    }
}
