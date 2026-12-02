import CDockShellPTY
import Foundation

/// Each channel owns a queue for writes that must wait for ring space. The
/// channel actor orders writers and checks cancellation before either path.
struct ProcessWriteQueue: Sendable {
    private let queue = DispatchQueue(label: "DockShell.process.write", autoreleaseFrequency: .workItem)

    func tryEnqueue(_ bytes: Data, in session: OpaquePointer) -> Bool {
        bytes.withUnsafeBytes { ds_pty_session_try_write(session, $0.baseAddress, $0.count) != 0 }
    }

    func withBackpressure(_ write: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try write() }) }
        }
    }
}
