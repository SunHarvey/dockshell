import Darwin
import DockShellDomain
import Foundation

/// The panel may select a directory through a system path such as /var.
/// Resolve its parent once. Below that boundary every component
/// is opened relative to a directory descriptor with O_NOFOLLOW.
final class SFTPTransferFolderScope: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "DockShell.SFTP.folders", qos: .utility, attributes: .concurrent)
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private let parent: Int32
    private let parentURL: URL
    private let selectedName: String
    private let lock = NSLock()
    // Bound on first opening an upload root or creating a download root. A
    // later replacement of its name never redirects reads or writes elsewhere.
    private var root: Int32 = -1
    private var rootName: String

    init(_ selection: URL) throws {
        try TransferPOSIX.validate(selection)
        parentURL = selection.deletingLastPathComponent()
        selectedName = selection.lastPathComponent
        rootName = selectedName
        parent = try TransferPOSIX.openDirectory(parentURL).0
    }

    deinit {
        let parent = parent, root = root
        Self.queue.async {
            if root >= 0 { Darwin.close(root) }
            Darwin.close(parent)
        }
    }

    static func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }

    /// Returns an independently open FD owned by the caller.
    func openDirectory(_ url: URL) throws -> Int32 {
        let components = try relativeComponents(url)
        let start: Int32 = try lock.withLock {
            guard components.first == rootName else { throw SFTPTransferError.invalidPath }
            if root < 0 { root = try Self.openChild(rootName, of: parent) }
            return try Self.openChild(".", of: root)
        }
        var current = start
        do {
            for component in components.dropFirst() {
                let next = try Self.openChild(component, of: current)
                Darwin.close(current)
                current = next
            }
            return current
        } catch {
            Darwin.close(current)
            throw error
        }
    }

    func list(_ url: URL) throws -> [SFTPTransferLocalEntry] {
        let fd = try openDirectory(url)
        guard let directory = fdopendir(fd) else {
            let failure = TransferPOSIX.error()
            Darwin.close(fd)
            throw failure
        }
        defer { closedir(directory) }
        var entries: [SFTPTransferLocalEntry] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw TransferPOSIX.error() }
                return entries
            }
            guard let name = Self.entryName(entry) else { throw SFTPTransferError.invalidPath }
            if name == "." || name == ".." { continue }
            guard TransferPOSIX.validName(name) else { throw SFTPTransferError.invalidPath }
            guard entries.count < 10_000 else { throw SFTPError.directoryLimit }
            let kind: SFTPTransferLocalEntry.Kind
            switch Int32(entry.pointee.d_type) {
            case DT_REG: kind = .file
            case DT_DIR: kind = .directory
            case DT_UNKNOWN:
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw TransferPOSIX.error() }
                switch info.st_mode & S_IFMT {
                case S_IFREG: kind = .file
                case S_IFDIR: kind = .directory
                default: kind = .other
                }
            default: kind = .other
            }
            entries.append(SFTPTransferLocalEntry(name: name, kind: kind))
        }
    }

    // Keep the byte-buffer closure outside the directory loop. Swift 6.3.3
    // can stall in closure lifetime analysis when it is declared in the loop.
    private static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        let length = Int(entry.pointee.d_namlen)
        return withUnsafeBytes(of: &entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }
    }

    func create(_ url: URL, numbered: Bool) throws -> URL {
        let components = try relativeComponents(url)
        if components.count == 1 {
            return try lock.withLock {
                guard root < 0, components[0] == selectedName else { throw SFTPTransferError.destinationChanged }
                let name = try Self.makeDirectory(in: parent, name: selectedName, numbered: numbered)
                root = try Self.openChild(name, of: parent)
                rootName = name
                return parentURL.appendingPathComponent(name, isDirectory: true)
            }
        }
        let parentURL = url.deletingLastPathComponent()
        let directory = try openDirectory(parentURL)
        defer { Darwin.close(directory) }
        let name = try Self.makeDirectory(in: directory, name: url.lastPathComponent, numbered: numbered)
        return parentURL.appendingPathComponent(name, isDirectory: true)
    }

    private func relativeComponents(_ url: URL) throws -> [String] {
        let prefix = parentURL.pathComponents, components = url.pathComponents
        guard url.isFileURL, components.starts(with: prefix), components.count > prefix.count else {
            throw SFTPTransferError.invalidPath
        }
        let relative = components.dropFirst(prefix.count)
        guard relative.allSatisfy(TransferPOSIX.validName) else { throw SFTPTransferError.invalidPath }
        return Array(relative)
    }

    private static func openChild(_ name: String, of directory: Int32) throws -> Int32 {
        let fd = openat(directory, name, directoryFlags)
        guard fd >= 0 else { throw TransferPOSIX.error() }
        return fd
    }

    private static func makeDirectory(in directory: Int32, name: String, numbered: Bool) throws -> String {
        for number in 0..<10_000 {
            var candidate = name
            if number > 0 {
                let suffix = " (" + String(number) + ")"
                while candidate.utf8.count + suffix.utf8.count > 255 { candidate.removeLast() }
                candidate += suffix
            }
            if mkdirat(directory, candidate, 0o700) == 0 { return candidate }
            guard errno == EEXIST else { throw TransferPOSIX.error() }
            guard numbered else { throw SFTPTransferError.destinationExists }
        }
        throw SFTPTransferError.destinationChanged
    }
}
