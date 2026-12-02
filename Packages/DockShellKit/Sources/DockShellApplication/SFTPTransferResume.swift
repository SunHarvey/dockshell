import CryptoKit
import DockShellDomain
import Foundation

extension SFTPFileTransferEngine {
    // An ordinary transfer failure (changed source, permissions, failed commit)
    // must not turn into a resumable interruption just because pause raced it.
    func suspensionReason(_ error: any Error, cancellation: SFTPTransferCancellation) async -> Bool? {
        guard !Task.isCancelled, !(await cancellation.isCancelled()) else { return nil }
        if error is SFTPTransferPauseRequested { return false }
        let remoteError: SFTPError?
        if case .remote(let cause) = error as? SFTPTransferError { remoteError = cause }
        else { remoteError = error as? SFTPError }
        switch remoteError {
        case .connectionClosed, .handshakeTimedOut, .status(6), .status(7): return true
        default: return nil
        }
    }

    func checkCancellationOnly(_ cancellation: SFTPTransferCancellation) async throws {
        try Task.checkCancellation()
        if await cancellation.isCancelled() { throw SFTPTransferError.cancelled }
    }

    // SFTP v3 has no portable inode or remote checksum. Compare bounded samples
    // from the beginning, interior and end of the verified prefix on a new handle.
    static func samples(through prefix: UInt64, read: (UInt64, Int) async throws -> Data) async throws
        -> [SFTPTransferCheckpoint.Sample] {
        let count = Int(min(prefix, 4096))
        guard count > 0 else { return [] }
        let last = prefix - UInt64(count)
        let offsets = Set([UInt64(0), last / 4, last / 2, (last / 4) * 3, last]).sorted()
        var samples: [SFTPTransferCheckpoint.Sample] = []
        for offset in offsets {
            let data = try await read(offset, count)
            guard data.count == count else { throw SFTPTransferError.sourceChanged }
            samples.append(.init(offset: offset, count: count, digest: Data(SHA256.hash(data: data))))
        }
        return samples
    }

    static func readExactly(_ count: Int, read: (Int) async throws -> Data?) async throws -> Data {
        var result = Data()
        while result.count < count {
            let remaining = count - result.count
            guard let bytes = try await read(remaining), !bytes.isEmpty, bytes.count <= remaining else {
                throw SFTPTransferError.sourceChanged
            }
            result.append(bytes)
        }
        return result
    }

    func verifySamples(_ samples: [SFTPTransferCheckpoint.Sample], handle: SFTPHandle,
                       client: any SFTPClient, mismatch: SFTPTransferError) async throws {
        let limit = await client.capabilities.maximumReadBytes
        guard limit > 0 else { throw SFTPError.invalidPacket }
        for sample in samples {
            var position = sample.offset
            let data: Data
            do {
                data = try await Self.readExactly(sample.count) { remaining in
                    let bytes = try await client.read(handle, offset: position, maximumBytes: min(remaining, limit))
                    position += UInt64(bytes?.count ?? 0)
                    return bytes
                }
            } catch SFTPTransferError.sourceChanged { throw mismatch }
            guard Data(SHA256.hash(data: data)) == sample.digest else { throw mismatch }
        }
    }

    func openUploadCheckpoint(_ checkpoint: SFTPTransferCheckpoint, path: RemotePath, client: any SFTPClient,
                              writable: Bool) async throws -> SFTPHandle {
        let named = try await client.attributes(of: path, followSymbolicLinks: false)
        guard validUploadStage(named, checkpoint: checkpoint) else { throw SFTPTransferError.destinationChanged }
        let options: SFTPOpenOptions = writable ? [.read, .write] : .read
        let handle = try await client.openFile(path, options: options, permissions: 0)
        do {
            let opened = try await client.attributes(of: handle)
            guard validUploadStage(opened, checkpoint: checkpoint),
                  sameStage(named, opened) else { throw SFTPTransferError.destinationChanged }
            try await verifySamples(checkpoint.samples, handle: handle, client: client, mismatch: .destinationChanged)
            return handle
        } catch {
            try? await client.closeHandle(handle)
            throw error
        }
    }

    private func validUploadStage(_ attrs: SFTPFileAttributes, checkpoint: SFTPTransferCheckpoint) -> Bool {
        guard case .upload(_, _, let maximum, let recorded) = checkpoint.storage,
              checkpoint.confirmedBytes > 0, !checkpoint.samples.isEmpty,
              let size = attrs.size, let permissions = attrs.permissions, permissions & 0o170000 == 0o100000,
              size >= checkpoint.confirmedBytes, size <= maximum, size <= checkpoint.totalBytes else { return false }
        return recorded.map { sameStage(attrs, $0) } ?? true
    }

    func sameStage(_ left: SFTPFileAttributes, _ right: SFTPFileAttributes) -> Bool {
        left.size == right.size && left.modificationTime == right.modificationTime
            && left.permissions == right.permissions && left.userID == right.userID && left.groupID == right.groupID
    }

    public func discard(_ checkpoint: SFTPTransferCheckpoint, client: (any SFTPClient)?) async -> [SFTPTransferLocation] {
        switch checkpoint.storage {
        case .unstarted: return []
        case .download(let destination, let url, _, _):
            return await destination.discard() ? [] : [.local(url)]
        case .upload(let path, _, _, _):
            guard let client else { return [.remote(path)] }
            do {
                let handle = try await openUploadCheckpoint(checkpoint, path: path, client: client, writable: false)
                try await client.closeHandle(handle)
                try await client.removeFile(path)
                return []
            } catch SFTPError.status(2) { return [] }
            catch { return [.remote(path)] }
        }
    }
}
