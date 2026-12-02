import Darwin
import DockShellDomain
import Foundation

/// An exported copy carries no marker. Legacy segments are counted but never unlinked.
enum TerminalLogHistory {
    private static let marker = "com.dockshell.log-segment"

    static func markSegment(_ fd: Int32, inode: ino_t) {
        var identity = inode
        // Filesystems without extended attributes can still record and export logs.
        _ = fsetxattr(fd, marker, &identity, MemoryLayout<ino_t>.size, 0, 0)
    }

    static func scan(_ url: URL, remove: Bool) throws -> TerminalLogUsage {
        let base = open(url.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if base < 0, errno == ENOENT { return TerminalLogUsage(totalBytes: 0, reclaimableBytes: 0) }
        guard base >= 0 else { throw TerminalLogError.unsafeFile }
        defer { close(base) }
        guard privateDirectory(base) else { throw TerminalLogError.unsafeFile }
        var total: Int64 = 0
        var reclaimable: Int64 = 0
        for name in try names(in: base, matching: { UUID(uuidString: $0)?.uuidString == $0 }) {
            let fd = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard privateDirectory(fd) else { continue }
            // A live store holds its shared lock even after disconnect, while a tab can export.
            let retired = flock(fd, LOCK_EX | LOCK_NB) == 0
            if remove && !retired { continue }
            var removed = false
            for segment in try names(in: fd, matching: isSegmentName) {
                var info = stat()
                guard fstatat(fd, segment, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_mode & 0o077 == 0, info.st_nlink == 1 else { continue }
                total += info.st_size
                guard retired else { continue }
                let file = openat(fd, segment, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard file >= 0 else { continue }
                defer { close(file) }
                var identity: ino_t = 0
                guard sameEntry(file, fd, segment), fgetxattr(file, marker, &identity, MemoryLayout<ino_t>.size, 0, 0) == MemoryLayout<ino_t>.size,
                      identity == info.st_ino else { continue }
                reclaimable += info.st_size
                if remove {
                    guard unlinkat(fd, segment, 0) == 0 else { throw TerminalLogError.writeFailed }
                    removed = true
                }
            }
            if removed && sameEntry(fd, base, name) {
                if unlinkat(base, name, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY { throw TerminalLogError.writeFailed }
            }
        }
        return TerminalLogUsage(totalBytes: total, reclaimableBytes: reclaimable)
    }

    private static func privateDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }

    private static func sameEntry(_ fd: Int32, _ parent: Int32, _ name: String) -> Bool {
        var opened = stat(), named = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0
            && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    private static func isSegmentName(_ name: String) -> Bool {
        name.utf8.count == 12 && name.hasSuffix(".log") && name.utf8.prefix(8).allSatisfy { (48...57).contains($0) }
    }

    // Snapshot names before unlinking entries from this directory.
    private static func names(in fd: Int32, matching: (String) -> Bool) throws -> [String] {
        var result: [String] = []
        let copy = dup(fd)
        guard copy >= 0 else { throw TerminalLogError.unavailable }
        guard let stream = fdopendir(copy) else { close(copy); throw TerminalLogError.unavailable }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw TerminalLogError.unavailable }
                return result
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if matching(name) { result.append(name) }
        }
    }
}
