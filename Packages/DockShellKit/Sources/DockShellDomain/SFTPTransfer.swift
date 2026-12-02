import Foundation

public enum SFTPTransferDirection: Sendable, Equatable { case upload, download }

public enum SFTPTransferLimits {
    public static let concurrentFiles = 3
    public static let requestsPerFile = 32
}

/// An immutable file or folder selection. Both endpoints are captured when queued, so
/// changing the browser directory cannot redirect an already selected transfer.
public struct SFTPTransferRequest: Identifiable, Sendable {
    public let id: UUID
    public let direction: SFTPTransferDirection
    public let localURL: URL
    public let remotePath: RemotePath
    public let isDirectory: Bool
    public init(id: UUID = UUID(), direction: SFTPTransferDirection, localURL: URL, remotePath: RemotePath,
                isDirectory: Bool = false) {
        self.id = id; self.direction = direction; self.localURL = localURL; self.remotePath = remotePath
        self.isDirectory = isDirectory
    }
}

public enum SFTPTransferStage: Sendable, Equatable { case transferring, committing, cleaning }
public struct SFTPTransferProgress: Sendable {
    public let bytes: UInt64
    public let totalBytes: UInt64
    public let stage: SFTPTransferStage
    /// Folder totals are discovered while walking the tree. Count only committed files.
    public let completedFiles: Int?
    public let currentFile: String?
    public let skippedItems: Int
    public let activeFileCount: Int
    public init(bytes: UInt64, totalBytes: UInt64, stage: SFTPTransferStage = .transferring,
                completedFiles: Int? = nil, currentFile: String? = nil, skippedItems: Int = 0,
                activeFileCount: Int = 0) {
        self.bytes = bytes; self.totalBytes = totalBytes; self.stage = stage
        self.completedFiles = completedFiles; self.currentFile = currentFile; self.skippedItems = skippedItems
        self.activeFileCount = activeFileCount
    }
}

public struct SFTPTransferConflict: Identifiable, Sendable {
    public let id: UUID
    public let requestID: UUID
    public let destinationName: Data
    public let direction: SFTPTransferDirection
    public let canReplace: Bool
    public init(id: UUID = UUID(), requestID: UUID, destinationName: Data,
                direction: SFTPTransferDirection, canReplace: Bool) {
        self.id = id; self.requestID = requestID; self.destinationName = destinationName
        self.direction = direction; self.canReplace = canReplace
    }
}
public enum SFTPTransferDecision: Sendable { case skip, replace, rename(String) }
public enum SFTPTransferOutcome: Sendable { case completed, completedAt(SFTPTransferLocation), skipped }
public enum SFTPTransferLocation: Sendable, Hashable { case local(URL), remote(RemotePath) }

/// Errors retain only typed categories and selected paths, never file contents,
/// credentials, server messages or raw operating-system diagnostic strings.
public enum SFTPTransferError: Error, Sendable, Equatable {
    case cancelled, invalidPath, unsupportedFile, sourceChanged, destinationChanged, destinationExists
    case localPermission, localIO, commitUncertain, notConnected, queueLimit
    case remote(SFTPError)
}
public struct SFTPTransferFailure: Error, Sendable {
    public let reason: SFTPTransferError
    public let residues: [SFTPTransferLocation]
    public let uncertainDestinations: [SFTPTransferLocation]
    public var uncertainDestination: SFTPTransferLocation? { uncertainDestinations.first }
    public let partialDirectory: SFTPTransferLocation?
    public init(_ reason: SFTPTransferError, residues: [SFTPTransferLocation] = [],
                uncertainDestination: SFTPTransferLocation? = nil, partialDirectory: SFTPTransferLocation? = nil,
                uncertainDestinations: [SFTPTransferLocation] = []) {
        self.reason = reason; self.residues = residues
        self.uncertainDestinations = (uncertainDestination.map { [$0] } ?? []) + uncertainDestinations
        self.partialDirectory = partialDirectory
    }
}

/// Cooperative cancellation lets an acknowledged RPC finish before removing
/// an owned temporary file. The connection owner may close an unresponsive peer.
public actor SFTPTransferCancellation {
    private var requested = false
    private var pause = false
    public init() {}
    public func requestCancellation() { requested = true }
    public func requestPause() { pause = true }
    public func isCancelled() -> Bool { requested }
    public func isPauseRequested() -> Bool { pause && !requested }
    public func check() throws {
        if requested { throw SFTPTransferError.cancelled }
        if pause { throw SFTPTransferPauseRequested() }
    }
}

public struct SFTPTransferPauseRequested: Error, Sendable {}

/// A live checkpoint belongs to exactly one queued file and authenticated server profile.
/// A new connection must validate staging and source before data may be appended.
public struct SFTPTransferCheckpoint: Sendable {
    package struct Sample: Sendable {
        package let offset: UInt64
        package let count: Int
        package let digest: Data
        package init(offset: UInt64, count: Int, digest: Data) {
            self.offset = offset; self.count = count; self.digest = digest
        }
    }
    package enum Storage: Sendable {
        case unstarted
        case upload(RemotePath, SFTPTransferLocalMetadata, maximumStagedSize: UInt64, stage: SFTPFileAttributes?)
        case download(any SFTPTransferDestination, URL, SFTPTransferLocalMetadata, SFTPFileAttributes)
    }
    public let request: SFTPTransferRequest
    public var requestID: UUID { request.id }
    public let confirmedBytes: UInt64
    public let totalBytes: UInt64
    package let storage: Storage
    package let samples: [Sample]
    public var location: SFTPTransferLocation? {
        switch storage {
        case .unstarted: nil
        case .upload(let path, _, _, _): .remote(path)
        case .download(_, let url, _, _): .local(url)
        }
    }
    public init(request: SFTPTransferRequest) {
        self.init(request: request, confirmedBytes: 0, totalBytes: 0, storage: .unstarted, samples: [])
    }
    package init(request: SFTPTransferRequest, confirmedBytes: UInt64, totalBytes: UInt64,
                 storage: Storage, samples: [Sample]) {
        self.request = request; self.confirmedBytes = confirmedBytes; self.totalBytes = totalBytes
        self.storage = storage; self.samples = samples
    }
}

public struct SFTPTransferSuspended: Error, Sendable {
    public let checkpoint: SFTPTransferCheckpoint
    public let disconnected: Bool
    public init(checkpoint: SFTPTransferCheckpoint, disconnected: Bool) {
        self.checkpoint = checkpoint; self.disconnected = disconnected
    }
}

/// Backend-neutral transfer of one selected file or directory. The queue owns authentication
/// and the connection. Conflict callbacks support alternate policies; the
/// default engine replaces uploads and allocates numbered download copies.
public protocol SFTPFileTransferring: Sendable {
    func perform(_ request: SFTPTransferRequest, client: any SFTPClient,
                 cancellation: SFTPTransferCancellation,
                 progress: @escaping @Sendable (SFTPTransferProgress) async -> Void,
                 resolveConflict: @escaping @Sendable (SFTPTransferConflict) async throws -> SFTPTransferDecision
    ) async throws -> SFTPTransferOutcome
}

public protocol SFTPResumableFileTransferring: SFTPFileTransferring {
    func performResumable(_ request: SFTPTransferRequest, checkpoint: SFTPTransferCheckpoint?,
                          client: any SFTPClient, cancellation: SFTPTransferCancellation,
                          progress: @escaping @Sendable (SFTPTransferProgress) async -> Void
    ) async throws -> SFTPTransferOutcome
    func discard(_ checkpoint: SFTPTransferCheckpoint, client: (any SFTPClient)?) async -> [SFTPTransferLocation]
}
