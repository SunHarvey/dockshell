import CryptoKit
import Darwin
import DockShellApplication
import DockShellDomain
import DockShellInfrastructure
import Foundation

/// Runs on the private loopback sshd. Cutting its TCP relay exercises a lost
/// connection, including requests whose acknowledgements never reached the client.
enum SFTPResumeVerification {
    struct Connection: Sendable {
        let client: any SFTPClient
        let disconnect: @Sendable () async -> Void

        func close() async {
            await disconnect()
            await client.shutdown()
        }
    }

    private static let mib = 1024 * 1024
    private static let gib = 1024 * mib

    static func run(root: URL, remoteDirectory: URL, large: Bool,
                    connect: @Sendable () async throws -> Connection) async throws {
        let size = large ? 5 * gib : 8 * mib
        let cutoff = large ? 4 * gib + gib / 8 : 4 * mib
        let original = root.appendingPathComponent("resume-source.bin")
        let downloaded = root.appendingPathComponent("resume-copy.bin")
        let remote = remoteDirectory.appendingPathComponent("resume-remote.bin")
        let expected = try writeFixture(original, size: size)
        let path = try RemotePath(remote.path)
        for direction in [SFTPTransferDirection.upload, .download] {
            let request = SFTPTransferRequest(direction: direction,
                localURL: direction == .upload ? original : downloaded, remotePath: path)
            try await transfer(request, size: size, cutoff: cutoff, large: large, connect: connect)
            let finalFile = direction == .upload ? remote : downloaded
            try M9SFTPIntegrationVerification.check(try digest(finalFile) == expected,
                                                    "Resumed file SHA-256 did not match the source")
        }
        if !large {
            try await verifyManualPause(source: original, remote: remote, root: root, connect: connect)
        }
        for folder in [root, remoteDirectory] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            try M9SFTPIntegrationVerification.check(!names.contains { $0.hasPrefix(".dockshell-") && $0.hasSuffix(".part") },
                                                     "Completed resume left staging data")
        }
        print("PASS SFTP resume: TCP interrupted in both directions, new authenticated connections, original offset and matching SHA-256", expected.map { String(format: "%02x", $0) }.joined())
    }

    private static func verifyManualPause(source: URL, remote: URL, root: URL,
                                          connect: @Sendable () async throws -> Connection) async throws {
        let engine = SFTPFileTransferEngine(localFiles: SystemSFTPTransferLocalFiles())
        let connection = try await connect()
        do {
            for direction in [SFTPTransferDirection.upload, .download] {
                let unused = root.appendingPathComponent("never-committed.bin")
                let target = remote.deletingLastPathComponent().appendingPathComponent("paused-upload.bin")
                let request = SFTPTransferRequest(direction: direction, localURL: direction == .upload ? source : unused,
                    remotePath: try RemotePath((direction == .upload ? target : remote).path))
                let token = SFTPTransferCancellation()
                let checkpoint: SFTPTransferCheckpoint
                do {
                    _ = try await engine.performResumable(request, checkpoint: nil, client: connection.client,
                        cancellation: token, progress: { progress in
                            if progress.bytes >= 2 * mib { await token.requestPause() }
                        })
                    throw VerificationError("Manual pause did not retain the transfer")
                } catch let paused as SFTPTransferSuspended {
                    try M9SFTPIntegrationVerification.check(!paused.disconnected && paused.checkpoint.confirmedBytes > 0,
                                                            "Manual pause lost its confirmed bytes")
                    checkpoint = paused.checkpoint
                }
                if direction == .download {
                    // Make the source size differ, independently of filesystem timestamp precision.
                    let changed = try FileHandle(forWritingTo: remote)
                    try changed.seekToEnd()
                    try changed.write(contentsOf: Data([42]))
                    try changed.close()
                    do {
                        _ = try await engine.performResumable(request, checkpoint: checkpoint, client: connection.client,
                            cancellation: SFTPTransferCancellation(), progress: { _ in })
                        throw VerificationError("A changed remote source was committed after pause")
                    } catch let failure as SFTPTransferFailure {
                        try M9SFTPIntegrationVerification.check(failure.reason == .sourceChanged, "Unexpected failure on changed source")
                    }
                } else {
                    let residues = await engine.discard(checkpoint, client: connection.client)
                    try M9SFTPIntegrationVerification.check(residues.isEmpty, "Discarding a paused upload left staging data")
                }
                try M9SFTPIntegrationVerification.check(!FileManager.default.fileExists(atPath: unused.path)
                    && !FileManager.default.fileExists(atPath: target.path), "Paused transfer replaced its final path")
            }
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
        print("PASS manual SFTP pause: discarded upload cleaned, changed source rejected and no partial final files")
    }

    private struct VerificationError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func transfer(_ request: SFTPTransferRequest, size: Int, cutoff: Int, large: Bool,
                                 connect: @Sendable () async throws -> Connection) async throws {
        let engine = SFTPFileTransferEngine(localFiles: SystemSFTPTransferLocalFiles())
        let first = try await connect()
        let interrupted = Progress(cutoff: UInt64(cutoff), large: large)
        let start = ContinuousClock.now
        var before = rusage()
        getrusage(RUSAGE_SELF, &before)
        let checkpoint: SFTPTransferCheckpoint
        do {
            _ = try await engine.performResumable(request, checkpoint: nil, client: first.client,
                cancellation: SFTPTransferCancellation(), progress: { progress in
                    if await interrupted.observe(progress) { await first.disconnect() }
                })
            throw VerificationError("A severed transfer unexpectedly completed")
        } catch let error as SFTPTransferSuspended {
            checkpoint = error.checkpoint
            await first.close()
            try M9SFTPIntegrationVerification.check(error.disconnected, "TCP interruption was classified as a manual pause")
        } catch {
            await first.close()
            throw error
        }
        try M9SFTPIntegrationVerification.check(
            checkpoint.requestID == request.id && checkpoint.confirmedBytes >= UInt64(large ? 4 * gib : mib)
            && checkpoint.confirmedBytes < UInt64(size), "Invalid contiguous offset after interruption")
        let second = try await connect()
        let resumed = Progress(cutoff: nil, large: large)
        do {
            _ = try await engine.performResumable(request, checkpoint: checkpoint, client: second.client,
                cancellation: SFTPTransferCancellation(), progress: { progress in _ = await resumed.observe(progress) })
            await second.close()
        } catch {
            await second.close()
            throw error
        }
        let firstProgress = await resumed.firstBytes
        try M9SFTPIntegrationVerification.check(firstProgress == checkpoint.confirmedBytes,
                                                 "The resumed transfer restarted at a different offset")
        if large {
            let seconds = durationSeconds(start.duration(to: .now))
            var after = rusage()
            getrusage(RUSAGE_SELF, &after)
            let cpu = cpuSeconds(after) - cpuSeconds(before)
            guard let steady = await interrupted.steadyMiBPerSecond else {
                throw VerificationError("Steady-state speed sample missing before interruption")
            }
            print(String(format: "MEASURE %@ window %d KiB: offset %llu, %.2f MiB/s incl reconnect, %.2f MiB/s steady, %.2fs wall, %.2fs client CPU, %.1f MiB process peak RSS",
                String(describing: request.direction), SFTPTransferLimits.requestsPerFile * 32,
                checkpoint.confirmedBytes, Double(size / mib) / seconds, steady, seconds, cpu, Double(after.ru_maxrss) / Double(mib)))
        }
    }

    private actor Progress {
        let cutoff: UInt64?
        let large: Bool
        var firstBytes: UInt64?
        private var didDisconnect = false
        private var reportedGiB = 0
        private var steadyStart: (UInt64, ContinuousClock.Instant)?
        private(set) var steadyMiBPerSecond: Double?

        init(cutoff: UInt64?, large: Bool) { self.cutoff = cutoff; self.large = large }

        func observe(_ progress: SFTPTransferProgress) -> Bool {
            guard progress.stage == .transferring else { return false }
            if firstBytes == nil { firstBytes = progress.bytes }
            if large {
                if cutoff != nil && steadyMiBPerSecond == nil {
                    if let (bytes, start) = steadyStart, progress.bytes >= UInt64(4 * gib) {
                        steadyMiBPerSecond = Double(progress.bytes - bytes) / Double(mib) / durationSeconds(start.duration(to: .now))
                    } else if steadyStart == nil && progress.bytes >= UInt64(gib / 4) {
                        steadyStart = (progress.bytes, .now)
                    }
                }
                let wholeGiB = Int(progress.bytes / UInt64(gib))
                if wholeGiB > reportedGiB {
                    reportedGiB = wholeGiB
                    print("SFTP fixture reached", wholeGiB, "GiB")
                }
            }
            guard let cutoff, !didDisconnect, progress.bytes >= cutoff else { return false }
            didDisconnect = true
            return true
        }
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func cpuSeconds(_ usage: rusage) -> Double {
        let user = usage.ru_utime, system = usage.ru_stime
        return Double(user.tv_sec + system.tv_sec) + Double(user.tv_usec + system.tv_usec) / 1e6
    }

    private static func writeFixture(_ url: URL, size: Int) throws -> SHA256.Digest {
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var hash = SHA256()
        var block = Data((0..<mib).map { UInt8(truncatingIfNeeded: ($0 >> 5) ^ $0) })
        for offset in stride(from: 0, to: size, by: mib) {
            // Give every SFTP-sized range a distinct 64-bit marker, even past 4 GiB.
            for position in stride(from: 0, to: mib, by: 32_768) {
                withUnsafeBytes(of: UInt64(offset + position).littleEndian) {
                    block.replaceSubrange(position..<(position + $0.count), with: $0)
                }
            }
            try autoreleasepool { try file.write(contentsOf: block) }
            hash.update(data: block)
        }
        return hash.finalize()
    }

    private static func digest(_ url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let block = try file.read(upToCount: mib), !block.isEmpty else { return false }
            hash.update(data: block)
            return true
        }) {}
        return hash.finalize()
    }
}
