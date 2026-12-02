import Darwin
import DockShellApplication
import DockShellDomain
import DockShellInfrastructure
import Foundation

extension M9SFTPIntegrationVerification {
    /// Both ends of this generated-key OpenSSH connection are private fixture directories.
    static func verifyFolderTransfers(_ client: any SFTPClient, root: URL, remoteDirectory: URL) async throws {
        let fm = FileManager.default
        let local = root.appendingPathComponent("folder-source")
        let downloads = root.appendingPathComponent("folder-downloads")
        let destination = remoteDirectory.appendingPathComponent("folder-tree")
        let remote = try await client.canonicalPath(RemotePath(".")).appending("folder-tree")
        let nested = "目录 😀"
        let relativeFile = nested + "/report.txt"
        let body = Data("fixture contents\n".utf8)
        let hidden = Data([0, 0xff, 1, 2])
        let retained = Data("remote only".utf8)
        for url in [local.appendingPathComponent(nested + "/empty"), downloads,
                    destination.appendingPathComponent(nested)] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try body.write(to: local.appendingPathComponent(relativeFile))
        try hidden.write(to: local.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(atPath: local.appendingPathComponent("loop").path, withDestinationPath: ".")
        try check(mkfifo(local.appendingPathComponent("pipe").path, 0o600) == 0, "Could not create disposable source FIFO")
        try Data("old version".utf8).write(to: destination.appendingPathComponent(relativeFile))
        try retained.write(to: destination.appendingPathComponent("keep.txt"))

        let upload = SFTPTransferRequest(direction: .upload, localURL: local, remotePath: remote, isDirectory: true)
        let uploaded = FolderProgressProbe()
        let result = try await transferFolder(upload, client, progress: { await uploaded.record($0) })
        guard case .completedAt(.remote(let actualRemote)) = result else {
            return try check(false, "Folder upload did not return its remote destination")
        }
        try check(actualRemote == remote, "Folder upload returned another destination")
        try check(try Data(contentsOf: destination.appendingPathComponent(relativeFile)) == body &&
                  Data(contentsOf: destination.appendingPathComponent("keep.txt")) == retained,
                  "Upload merge lost a remote-only file or did not replace matching content")
        try check(try Set(fm.contentsOfDirectory(atPath: destination.path)) == [nested, ".hidden", "keep.txt"],
                  "Folder upload followed a symlink or included a special file or staging file")
        try check(try fm.contentsOfDirectory(atPath: destination.appendingPathComponent(nested + "/empty").path).isEmpty,
                  "Folder upload lost an empty subdirectory")
        try check(await uploaded.finished(files: 2, bytes: body.count + hidden.count, skips: 2),
                  "Upload progress lost file counts, skipped entries, filename or byte counts")

        try fm.createSymbolicLink(atPath: destination.appendingPathComponent("remote-link").path, withDestinationPath: ".")
        try check(mkfifo(destination.appendingPathComponent("remote-pipe").path, 0o600) == 0, "Could not create disposable remote FIFO")
        let target = downloads.appendingPathComponent("logs")
        let download = SFTPTransferRequest(direction: .download, localURL: target, remotePath: remote, isDirectory: true)
        for expected in ["logs", "logs (1)", "logs (2)"] {
            let progress = FolderProgressProbe()
            let copied = try await transferFolder(download, client, progress: { await progress.record($0) })
            guard case .completedAt(.local(let actual)) = copied else {
                return try check(false, "Folder download did not return its actual local destination")
            }
            try check(actual.lastPathComponent == expected, "Repeated folder download chose the wrong name")
            try check(try Set(fm.contentsOfDirectory(atPath: actual.path)) == [nested, ".hidden", "keep.txt"] &&
                      Set(fm.contentsOfDirectory(atPath: actual.appendingPathComponent(nested).path)) == ["report.txt", "empty"],
                      "Folder download lost the directory structure or copied a link/FIFO")
            try check(try Data(contentsOf: actual.appendingPathComponent(relativeFile)) == body &&
                      Data(contentsOf: actual.appendingPathComponent(".hidden")) == hidden &&
                      Data(contentsOf: actual.appendingPathComponent("keep.txt")) == retained,
                      "Recursive download changed file contents")
            try check(await progress.finished(files: 3, bytes: body.count + hidden.count + retained.count, skips: 2),
                      "Download progress lost file counts, skipped entries, filename or byte counts")
            if expected == "logs" {
                try Data().write(to: actual.appendingPathComponent("only-in-first"))
            }
        }
        try check(fm.fileExists(atPath: target.appendingPathComponent("only-in-first").path),
                  "A repeated download modified the existing folder")

        // An existing directory-shaped symlink at the destination is a conflict.
        // A merge must never create files inside the location it references.
        let outside = root.appendingPathComponent("other-directory")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let blocked = local.appendingPathComponent("linked-target")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
        try body.write(to: blocked.appendingPathComponent("child.txt"))
        let linkedTarget = destination.appendingPathComponent("linked-target").path
        try fm.createSymbolicLink(atPath: linkedTarget, withDestinationPath: outside.path)
        do {
            _ = try await transferFolder(upload, client, progress: { _ in })
            try check(false, "Folder upload followed an existing destination symlink")
        } catch let failure as SFTPTransferFailure {
            try check(failure.reason == .unsupportedFile, "Unexpected error while checking the destination symlink: \(failure.reason)")
        }
        try check(try fm.contentsOfDirectory(atPath: outside.path).isEmpty &&
                  fm.destinationOfSymbolicLink(atPath: linkedTarget) == outside.path,
                  "Folder merge wrote through or replaced the destination symlink")

        try await verifyFolderParallelism(client, root: root)
        try await verifyFolderCancellation(client, root: root, remoteDirectory: remoteDirectory)
        print("PASS recursive SFTP: real folder upload/merge and numbered downloads, nested and empty directories, hidden files, skipped links/FIFOs and aggregate progress")
        print("PASS recursive SFTP cancellation: interrupted upload preserves previous remote file; interrupted download leaves no partial file")
    }

    private static func verifyFolderParallelism(_ client: any SFTPClient, root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("parallel-source")
        let remote = try await client.canonicalPath(RemotePath(".")).appending("parallel-folder")
        let names = (0..<6).map { "sub-" + String($0) + "/sample" }
        let data = Data(repeating: 0x77, count: 32_769)
        for name in names {
            let file = source.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        // Every file lives in a different subdirectory and has the same basename;
        // the gate forces measurable overlap without using wall-clock throughput.
        let upload = SFTPTransferRequest(direction: .upload, localURL: source, remotePath: remote, isDirectory: true)
        let width = SFTPTransferLimits.concurrentFiles
        let peer = FolderConcurrencyPeer(client, handles: 16)
        let progress = FolderProgressProbe()
        _ = try await transferFolder(upload, peer, progress: { await progress.record($0) })
        try check(await peer.peakFiles == width, "Folder upload did not fill exactly the configured file slots")
        try check(await progress.finished(files: names.count, bytes: names.count * data.count, skips: 0),
                  "Concurrent folder progress lost bytes or file completions")
        for handles in [16, 2, 1] {
            let limited = FolderConcurrencyPeer(client, handles: handles)
            let target = root.appendingPathComponent("download-handles-" + String(handles))
            let request = SFTPTransferRequest(direction: .download, localURL: target, remotePath: remote, isDirectory: true)
            _ = try await transferFolder(request, limited, progress: { _ in })
            try check(await limited.peakFiles == min(handles, width), "Folder download exceeded or underused the handle budget")
            for name in names {
                try check(try Data(contentsOf: target.appendingPathComponent(name)) == data, "Concurrent sibling file contents changed")
            }
        }

        let lostReplies = FolderConcurrencyPeer(client, handles: 16, loseRenameReplies: true)
        do {
            _ = try await transferFolder(upload, lostReplies, progress: { _ in })
            try check(false, "Folder upload silently discarded unknown rename results")
        } catch let error as SFTPTransferFailure {
            try check(error.reason == .commitUncertain && Set(error.uncertainDestinations).count == width &&
                      Set(error.residues).count == width && error.partialDirectory == .remote(remote),
                      "Concurrent folder failure omitted a pending destination or staging path")
        }
        print("PASS parallel folders: overlapping cross-directory files, 3/2/1 file limits, monotonic progress and all uncertain commits retained")
    }

    private static func verifyFolderCancellation(_ client: any SFTPClient, root: URL, remoteDirectory: URL) async throws {
        let fm = FileManager.default
        let local = root.appendingPathComponent("cancel-source")
        let destination = remoteDirectory.appendingPathComponent("cancel-tree")
        let remote = try await client.canonicalPath(RemotePath(".")).appending("cancel-tree")
        try fm.createDirectory(at: local, withIntermediateDirectories: false)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let previous = Data("must survive cancellation".utf8)
        let larger = Data(repeating: 0xa5, count: 600_000)
        try previous.write(to: destination.appendingPathComponent("changing.bin"))
        try larger.write(to: local.appendingPathComponent("changing.bin"))
        let download = root.appendingPathComponent("cancel-download")
        for direction in [SFTPTransferDirection.upload, .download] {
            if direction == .download { try larger.write(to: destination.appendingPathComponent("changing.bin")) }
            let url = direction == .upload ? local : download
            let request = SFTPTransferRequest(direction: direction, localURL: url, remotePath: remote, isDirectory: true)
            let token = SFTPTransferCancellation()
            do {
                _ = try await transferFolder(request, client, cancellation: token) { event in
                    if event.bytes > 0 { await token.requestCancellation() }
                }
                try check(false, "A cancelled recursive transfer reported success")
            } catch let failure as SFTPTransferFailure {
                try check(failure.reason == .cancelled && failure.residues.isEmpty,
                          "Folder cancellation did not clean up its partial file")
                switch failure.partialDirectory {
                case .remote(let path) where direction == .upload:
                    try check(path == remote, "Cancelled folder upload lost the path of the partial tree")
                case .local(let path) where direction == .download:
                    try check(path.path == download.path, "Cancelled folder download lost the path of the partial tree")
                default: try check(false, "Folder cancellation omitted the partial tree destination")
                }
            }
            if direction == .upload {
                try check(try fm.contentsOfDirectory(atPath: destination.path) == ["changing.bin"] &&
                          Data(contentsOf: destination.appendingPathComponent("changing.bin")) == previous,
                          "Cancelled folder upload changed the original or retained a staging file")
            } else if fm.fileExists(atPath: download.path) {
                try check(try fm.contentsOfDirectory(atPath: download.path).isEmpty,
                          "Cancelled folder download left a partially transferred file")
            }
        }
    }

    private static func transferFolder(_ request: SFTPTransferRequest, _ client: any SFTPClient,
                                       cancellation: SFTPTransferCancellation = SFTPTransferCancellation(),
                                       progress: @escaping @Sendable (SFTPTransferProgress) async -> Void
    ) async throws -> SFTPTransferOutcome {
        try await SFTPFileTransferEngine(localFiles: SystemSFTPTransferLocalFiles())
            .perform(request, client: client, cancellation: cancellation, progress: progress) { _ in
                throw SFTPTransferError.destinationExists
            }
    }
}

private actor FolderProgressProbe {
    private var latest: SFTPTransferProgress?
    private var sawFilename = false
    private var monotonic = true

    func record(_ value: SFTPTransferProgress) {
        if let latest, value.bytes < latest.bytes || (value.completedFiles ?? 0) < (latest.completedFiles ?? 0) {
            monotonic = false
        }
        if let current = value.currentFile, !current.isEmpty { sawFilename = true }
        latest = value
    }

    func finished(files: Int, bytes: Int, skips: Int) -> Bool {
        monotonic && sawFilename && latest?.bytes == UInt64(bytes) &&
            latest?.completedFiles == files && latest?.skippedItems == skips
    }
}

/// Instruments the real loopback client at the handle boundary. The first wave
/// waits until every expected slot is occupied; serial code deterministically fails.
private actor FolderConcurrencyPeer: SFTPClient {
    let client: any SFTPClient
    let handles: Int
    let loseRenameReplies: Bool
    private var openFiles = 0
    private var listing = 0
    private var renames = 0
    private(set) var peakFiles = 0

    init(_ client: any SFTPClient, handles: Int, loseRenameReplies: Bool = false) {
        self.client = client; self.handles = handles; self.loseRenameReplies = loseRenameReplies
    }
    var capabilities: SFTPCapabilities {
        get async {
            let base = await client.capabilities
            return SFTPCapabilities(supportsAtomicRename: base.supportsAtomicRename, maximumReadBytes: base.maximumReadBytes,
                                    maximumWriteBytes: base.maximumWriteBytes, maximumOpenHandles: handles)
        }
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw SFTPError.requestLimit }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func openFile(_ path: RemotePath, options: SFTPOpenOptions, permissions: UInt32) async throws -> SFTPHandle {
        guard openFiles + listing < handles else { throw SFTPError.requestLimit }
        openFiles += 1
        peakFiles = max(peakFiles, openFiles)
        do {
            try await waitUntil { peakFiles >= min(handles, SFTPTransferLimits.concurrentFiles) }
            return try await client.openFile(path, options: options, permissions: permissions)
        } catch {
            openFiles -= 1
            throw error
        }
    }
    func closeHandle(_ handle: SFTPHandle) async throws {
        defer { openFiles -= 1 }
        try await client.closeHandle(handle)
    }
    func listDirectory(_ path: RemotePath, maximumEntries: Int) async throws -> [SFTPDirectoryEntry] {
        guard openFiles + listing < handles else { throw SFTPError.requestLimit }
        listing += 1
        defer { listing -= 1 }
        return try await client.listDirectory(path, maximumEntries: maximumEntries)
    }
    func rename(_ source: RemotePath, to destination: RemotePath, replaceExisting: Bool) async throws {
        try await client.rename(source, to: destination, replaceExisting: replaceExisting)
        if loseRenameReplies {
            renames += 1
            try await waitUntil { renames == SFTPTransferLimits.concurrentFiles }
            throw SFTPError.connectionClosed
        }
    }
    func canonicalPath(_ path: RemotePath) async throws -> RemotePath { try await client.canonicalPath(path) }
    func attributes(of path: RemotePath, followSymbolicLinks: Bool) async throws -> SFTPFileAttributes {
        try await client.attributes(of: path, followSymbolicLinks: followSymbolicLinks)
    }
    func attributes(of handle: SFTPHandle) async throws -> SFTPFileAttributes { try await client.attributes(of: handle) }
    func read(_ handle: SFTPHandle, offset: UInt64, maximumBytes: Int) async throws -> Data? {
        try await client.read(handle, offset: offset, maximumBytes: maximumBytes)
    }
    func write(_ handle: SFTPHandle, offset: UInt64, data: Data) async throws { try await client.write(handle, offset: offset, data: data) }
    func removeFile(_ path: RemotePath) async throws { try await client.removeFile(path) }
    func createDirectory(_ path: RemotePath, permissions: UInt32) async throws { try await client.createDirectory(path, permissions: permissions) }
    func removeDirectory(_ path: RemotePath) async throws { try await client.removeDirectory(path) }
    func shutdown() async { }
}
