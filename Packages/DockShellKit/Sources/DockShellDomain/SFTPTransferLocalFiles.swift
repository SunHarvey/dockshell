import Foundation

/// A file snapshot used to detect changes while transferring. Identity is an
/// opaque local fingerprint; it is never persisted or sent to the SSH server.
public struct SFTPTransferLocalMetadata: Sendable, Equatable {
    public let size: UInt64
    public let permissions: UInt32
    public let isRegular: Bool
    public let identity: Data
    public init(size: UInt64, permissions: UInt32, isRegular: Bool, identity: Data) {
        self.size = size; self.permissions = permissions; self.isRegular = isRegular; self.identity = identity
    }
}

public protocol SFTPTransferSource: Sendable {
    func metadata() async throws -> SFTPTransferLocalMetadata
    func read(maxBytes: Int) async throws -> Data?
    func seek(to offset: UInt64) async throws
    func close() async
}

/// Anchors one selected destination directory. Staging data and the final
/// rename remain in this directory; changing a name never changes its parent.
public protocol SFTPTransferDestination: Sendable {
    func currentURL() async -> URL
    func temporaryURL() async -> URL
    func inspect() async throws -> SFTPTransferLocalMetadata?
    func selectName(_ name: String) async throws
    func write(_ bytes: Data, offset: UInt64) async throws
    func readForResume(offset: UInt64, maximumBytes: Int) async throws -> Data
    func suspend(at offset: UInt64) async throws -> SFTPTransferLocalMetadata
    func validateResume(at offset: UInt64, expected: SFTPTransferLocalMetadata) async throws
    /// A nil snapshot requests an atomic no-overwrite commit. If the name is
    /// taken, throw destinationExists and retain the synced staging data so the
    /// caller can select another name and retry without downloading it again.
    func commit(replacing expected: SFTPTransferLocalMetadata?) async throws
    /// Removes only this writer's uncommitted temporary file. False means a
    /// known temporary location must be reported for manual inspection.
    func discard() async -> Bool
}

public extension SFTPTransferSource {
    func seek(to offset: UInt64) async throws { throw SFTPTransferError.unsupportedFile }
}

public extension SFTPTransferDestination {
    func readForResume(offset: UInt64, maximumBytes: Int) async throws -> Data { throw SFTPTransferError.unsupportedFile }
    func suspend(at offset: UInt64) async throws -> SFTPTransferLocalMetadata { throw SFTPTransferError.unsupportedFile }
    func validateResume(at offset: UInt64, expected: SFTPTransferLocalMetadata) async throws {
        throw SFTPTransferError.unsupportedFile
    }
}

public protocol SFTPTransferLocalFiles: Sendable {
    func openSource(_ url: URL) async throws -> any SFTPTransferSource
    func prepareDestination(_ url: URL) async throws -> any SFTPTransferDestination
    /// Pins the selected parent. All subsequent access to the tree, including
    /// individual file transfers, uses this scope instead of following paths anew.
    func folderScope(for rootURL: URL) async throws -> any SFTPTransferLocalFiles
    func listDirectory(_ url: URL) async throws -> [SFTPTransferLocalEntry]
    /// Creates a new directory atomically. When requested, a name collision
    /// chooses the next numbered sibling and returns its actual URL.
    func createDirectory(_ url: URL, numbered: Bool) async throws -> URL
}

public struct SFTPTransferLocalEntry: Sendable {
    public enum Kind: Sendable { case file, directory, other }
    public let name: String
    public let kind: Kind

    public init(name: String, kind: Kind) {
        self.name = name
        self.kind = kind
    }
}
