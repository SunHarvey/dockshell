import DockShellDomain
import Foundation

/// Original bounded SFTP v3 encoding. Wire integers use network byte order.
enum SFTPWire {
    static let maximumPacketBytes = 1_048_576
    // Three file windows use up to 96 frames. Leave room for framing and control traffic.
    static let maximumOutstandingFrames = 128
    static let maximumOutstandingWriteBytes = 4 * 1_024 * 1_024
    static func uint32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
    static func uint64(_ value: UInt64) -> Data { uint32(UInt32(value >> 32)) + uint32(UInt32(truncatingIfNeeded: value)) }
    static func string(_ value: Data) -> Data { uint32(UInt32(value.count)) + value }
    static func frame(_ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= maximumPacketBytes else { throw SFTPError.packetTooLarge }
        return uint32(UInt32(payload.count)) + payload
    }

    static func writeFrame(id: UInt32, handle: Data, offset: UInt64, data: Data) throws -> Data {
        // type, id, handle length, offset, data length
        let fixedBytes = 1 + 4 + 4 + 8 + 4
        guard handle.count <= maximumPacketBytes - fixedBytes,
              data.count <= maximumPacketBytes - fixedBytes - handle.count else { throw SFTPError.packetTooLarge }
        let length = fixedBytes + handle.count + data.count
        var packet = Data(capacity: 4 + length)
        appendInteger(UInt32(length), to: &packet)
        packet.append(6) // SSH_FXP_WRITE
        appendInteger(id, to: &packet)
        appendInteger(UInt32(handle.count), to: &packet)
        packet.append(handle)
        appendInteger(offset, to: &packet)
        appendInteger(UInt32(data.count), to: &packet)
        packet.append(data)
        return packet
    }

    private static func appendInteger<T: FixedWidthInteger>(_ value: T, to packet: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { packet.append(contentsOf: $0) }
    }

    struct Reader {
        let data: Data
        private(set) var offset = 0
        var remaining: Int { data.count - offset }
        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw SFTPError.invalidPacket }
            defer { offset += count }
            let start = data.startIndex + offset
            return Data(data[start..<(start + count)])
        }
        private mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let count = MemoryLayout<T>.size
            guard count <= remaining else { throw SFTPError.invalidPacket }
            defer { offset += count }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self).bigEndian }
        }
        mutating func byte() throws -> UInt8 { try integer(UInt8.self) }
        mutating func uint32() throws -> UInt32 { try integer(UInt32.self) }
        mutating func uint64() throws -> UInt64 { try integer(UInt64.self) }
        mutating func string(maximum: Int = maximumPacketBytes) throws -> Data {
            try bytes(stringLength(maximum: maximum))
        }
        mutating func skipString(maximum: Int = maximumPacketBytes) throws {
            let count = try stringLength(maximum: maximum)
            offset += count
        }
        private mutating func stringLength(maximum: Int) throws -> Int {
            let length = try uint32()
            guard UInt64(length) <= UInt64(maximum) else { throw SFTPError.packetTooLarge }
            guard Int(length) <= remaining else { throw SFTPError.invalidPacket }
            return Int(length)
        }
        mutating func attributes() throws -> SFTPFileAttributes {
            let flags = try uint32()
            guard flags & ~UInt32(0x8000000f) == 0 else { throw SFTPError.invalidPacket }
            let size: UInt64? = flags & 1 != 0 ? try uint64() : nil
            let uid: UInt32? = flags & 2 != 0 ? try uint32() : nil
            let gid: UInt32? = flags & 2 != 0 ? try uint32() : nil
            let permissions: UInt32? = flags & 4 != 0 ? try uint32() : nil
            let access: UInt32? = flags & 8 != 0 ? try uint32() : nil
            let modified: UInt32? = flags & 8 != 0 ? try uint32() : nil
            if flags & 0x80000000 != 0 {
                let count = try uint32()
                guard count <= 64 else { throw SFTPError.invalidPacket }
                for _ in 0..<count { try skipString(); try skipString() }
            }
            return SFTPFileAttributes(size: size, userID: uid, groupID: gid, permissions: permissions,
                                      accessTime: access, modificationTime: modified)
        }
        func requireEnd() throws { guard remaining == 0 else { throw SFTPError.invalidPacket } }
    }

    /// A single reader owns framing across arbitrary pipe fragmentation/coalescing.
    struct Framer: Sendable {
        let channel: any SFTPByteChannel
        private var buffer = Data()
        init(channel: any SFTPByteChannel) { self.channel = channel }
        mutating func next() async throws -> Data {
            while buffer.count < 4 { try await fill() }
            let size = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            guard size > 0 else { throw SFTPError.invalidPacket }
            guard size <= maximumPacketBytes else { throw SFTPError.packetTooLarge }
            let length = Int(size) + 4
            while buffer.count < length { try await fill() }
            let start = buffer.startIndex
            let packet = buffer[(start + 4)..<(start + length)]
            buffer = length == buffer.count ? Data() : buffer.dropFirst(length)
            return packet
        }
        private mutating func fill() async throws {
            try Task.checkCancellation()
            guard let bytes = try await channel.read(maxBytes: 65_536), !bytes.isEmpty else {
                throw SFTPError.connectionClosed
            }
            guard bytes.count <= 65_536, buffer.count + bytes.count <= maximumPacketBytes + 65_540 else {
                throw SFTPError.packetTooLarge
            }
            if buffer.isEmpty {
                buffer = bytes
            } else {
                // Reclaim consumed space only when a partial packet needs another read.
                if buffer.startIndex != 0 { buffer = Data(buffer) }
                buffer.append(bytes)
            }
        }
    }
}

/// Actor isolation alone does not serialize a write across suspension. This gate
/// keeps complete frames ordered even if a byte-channel implementation suspends.
actor SFTPPacketWriter {
    let channel: any SFTPByteChannel
    private var busy = false
    private var closed = false
    private var admittedFrames = 0
    private var admittedBytes = 0
    private var waiters: [CheckedContinuation<Void, any Error>] = []
    init(channel: any SFTPByteChannel) { self.channel = channel }
    func send(_ packet: Data) async throws {
        guard !closed else { throw SFTPError.connectionClosed }
        guard admittedFrames < SFTPWire.maximumOutstandingFrames,
              packet.count <= SFTPWire.maximumOutstandingWriteBytes - admittedBytes else {
            throw SFTPError.requestLimit
        }
        admittedFrames += 1
        admittedBytes += packet.count
        defer { admittedFrames -= 1; admittedBytes -= packet.count }
        if busy {
            try await withCheckedThrowingContinuation { waiters.append($0) }
        } else { busy = true }
        defer { release() }
        try Task.checkCancellation()
        guard !closed else { throw SFTPError.connectionClosed }
        try await channel.write(packet)
    }
    func close() {
        closed = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(throwing: SFTPError.connectionClosed) }
    }
    private func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }
}
