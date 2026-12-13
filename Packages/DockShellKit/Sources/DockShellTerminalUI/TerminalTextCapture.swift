import DockShellDomain
import DockShellApplication
import Foundation
@preconcurrency import SwiftTerm

/// Capture driven by actual parser callbacks, not ANSI-stripping regular expressions.
/// Its owner must serialize feed/callback/resize operations on one actor or MainActor.
@MainActor
final class TerminalTextCapture {
    private var prefix: BoundedUTF8Tail
    private var nextRow: Int?
    private var alternate = false
    private(set) var enabled = true
    private var omitCurrentLine = false
    // SwiftTerm retains the normal buffer when activating the alternate screen.
    // Keep its cursor row, and translate it only at the screen-switch boundary.
    private var normalCursorLine: BufferLine?
    private var cachedBufferLength = 0
    private var restoredPrefix = Data()
    private var carriedRemovedBytes: UInt64 = 0
    private var inspectRestoredLine = false
    private var emitted: [TerminalLogEvent] = []
    private(set) var discontinuities = 0

    init(maximumLineBytes: Int = 5_000_000) {
        prefix = BoundedUTF8Tail(capacity: maximumLineBytes)
    }

    func updateBudget(_ bytes: Int) {
        guard prefix.capacity != bytes else { return }
        var replacement = BoundedUTF8Tail(capacity: bytes)
        replacement.append(prefix.data())
        carriedRemovedBytes += prefix.removedBytes
        prefix = replacement
    }

    func begin(_ terminal: Terminal) {
        alternate = terminal.isCurrentBufferAlternate
        let cursor = absoluteCursorRow(terminal)
        nextRow = cursor
        inspectRestoredLine = alternate
        omitCurrentLine = false
        guard !alternate else { return }
        // A soft-wrapped prompt is one logical line. Seed only its completed
        // display rows; leave the cursor row live so edits and snapshots agree.
        var start = cursor
        while start > terminal.buffer.totalLinesTrimmed, terminal.getScrollInvariantLine(row: start)?.isWrapped == true {
            start -= 1
        }
        for row in start..<cursor {
            prefix.append(text(of: terminal.getScrollInvariantLine(row: row), in: terminal))
        }
        normalCursorLine = terminal.getScrollInvariantLine(row: cursor)
    }

    func linefeed(_ terminal: Terminal) { drain(terminal, isLinefeed: true) }
    func scrolled(_ terminal: Terminal) { drain(terminal, isLinefeed: false) }
    func didFeed(_ terminal: Terminal) {
        if let cursor = drain(terminal, isLinefeed: false) { normalCursorLine = terminal.getScrollInvariantLine(row: cursor) }
    }

    func bufferActivated(_ terminal: Terminal, at: Date) {
        guard enabled else { return }
        let nowAlternate = terminal.isCurrentBufferAlternate
        guard nowAlternate != alternate else {
            // RIS may replace the normal buffer without entering alternate screen.
            prefix.clear(); nextRow = absoluteCursorRow(terminal)
            restoredPrefix.removeAll(); carriedRemovedBytes = 0
            return
        }
        if nowAlternate {
            let visible = omitCurrentLine ? Data() : text(of: normalCursorLine, in: terminal)
            if !omitCurrentLine {
                var pending = prefix
                pending.append(visible.starts(with: restoredPrefix) ? visible.dropFirst(restoredPrefix.count) : visible)
                if pending.removedBytes + carriedRemovedBytes > 0 { emitted.append(.truncatedLongLine) }
                if pending.count > 0 { emitted.append(.text(pending.data() + Data([10]))) }
            }
            restoredPrefix = visible
            normalCursorLine = nil
        }
        prefix.clear()
        carriedRemovedBytes = 0
        alternate = nowAlternate
        nextRow = absoluteCursorRow(terminal)
        if nowAlternate {
            inspectRestoredLine = omitCurrentLine
        } else {
            // SwiftTerm has already restored the normal buffer and cursor here.
            // Only a partial line needs omission; a blank prompt must accept new output.
            omitCurrentLine = inspectRestoredLine && cursorLineIsPartial(terminal)
            if inspectRestoredLine { restoredPrefix.removeAll() }
            inspectRestoredLine = false
        }
        emitted.append(.alternateScreen(entered: nowAlternate, at: at))
    }

    func pause(_ terminal: Terminal) {
        guard enabled else { return }
        let tail = pendingSnapshot(terminal)
        if tail.removedBytes > 0 { emitted.append(.truncatedLongLine) }
        if !tail.data.isEmpty { emitted.append(.text(tail.data + Data([10]))) }
        enabled = false
        prefix = BoundedUTF8Tail(capacity: prefix.capacity)
        normalCursorLine = nil
        restoredPrefix.removeAll(); carriedRemovedBytes = 0
        nextRow = nil
    }

    func resume(_ terminal: Terminal) {
        guard !enabled else { return }
        enabled = true
        prefix.clear()
        restoredPrefix.removeAll(); carriedRemovedBytes = 0
        begin(terminal)
    }

    /// Reflow is not new terminal output. Preserve the pending logical line across resize.
    func willResize(_ terminal: Terminal) -> TerminalLogTail { pendingSnapshot(terminal) }

    func didResize(_ terminal: Terminal, pending: TerminalLogTail) {
        guard enabled else { return }
        nextRow = absoluteCursorRow(terminal)
        prefix.clear()
        carriedRemovedBytes = pending.removedBytes
        guard !alternate, !omitCurrentLine else { return }
        let visible = visibleCursorLine(terminal)
        if pending.data.suffix(visible.count) == visible {
            prefix.append(pending.data.dropLast(visible.count))
        } else if !pending.data.isEmpty {
            // A complex reflow/cursor-edit combination needs a defined production policy.
            // Report the limitation instead of claiming a complete transcript.
            discontinuities += 1
            if enabled { emitted.append(.discontinuity) }
        }
        normalCursorLine = nextRow.flatMap { terminal.getScrollInvariantLine(row: $0) }
    }

    func pendingText(_ terminal: Terminal) -> Data { pendingSnapshot(terminal).data }

    func pendingSnapshot(_ terminal: Terminal) -> TerminalLogTail {
        guard enabled, !alternate, !omitCurrentLine else { return .empty }
        var tail = prefix
        let visible = visibleCursorLine(terminal)
        tail.append(visible.starts(with: restoredPrefix) ? visible.dropFirst(restoredPrefix.count) : visible)
        return TerminalLogTail(data: tail.data(), removedBytes: tail.removedBytes + carriedRemovedBytes)
    }

    /// The production adapter must drain after every bounded IO-pump batch;
    /// this probe-only harness does not replace the production backpressure contract.
    func takeEvents() -> [TerminalLogEvent] {
        let result = emitted
        emitted.removeAll(keepingCapacity: true)
        return result
    }

    @discardableResult
    private func drain(_ terminal: Terminal, isLinefeed: Bool) -> Int? {
        guard enabled, !alternate else { return nil }
        let cursor = absoluteCursorRow(terminal)
        let oldest = terminal.buffer.totalLinesTrimmed
        if nextRow == nil { nextRow = cursor }
        if nextRow! < oldest {
            discontinuities += 1
            emitted.append(.discontinuity)
            prefix.clear(); nextRow = oldest
        }
        if cursor < nextRow! {
            // CUP/clear/redraw moved back into the screen. An append-only text transcript
            // cannot replace old records. Start from the newly completed row on an LF.
            prefix.clear()
            restoredPrefix.removeAll()
            nextRow = isLinefeed ? max(oldest, cursor - 1) : cursor
        }
        while let row = nextRow, row < cursor {
            guard let line = terminal.getScrollInvariantLine(row: row) else { break }
            let continuation = terminal.getScrollInvariantLine(row: row + 1)?.isWrapped == true
            if !omitCurrentLine {
                let text = line.translateToString(trimRight: true,
                    skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) })
                    .replacingOccurrences(of: "\0", with: " ")
                let bytes = Data(text.utf8)
                prefix.append(bytes.starts(with: restoredPrefix) ? bytes.dropFirst(restoredPrefix.count) : bytes)
                restoredPrefix.removeAll()
            }
            nextRow = row + 1
            if !continuation {
                if !omitCurrentLine {
                    if prefix.removedBytes + carriedRemovedBytes > 0 { emitted.append(.truncatedLongLine) }
                    emitted.append(.text(prefix.data() + Data([10])))
                }
                prefix.clear(); omitCurrentLine = false
                restoredPrefix.removeAll(); carriedRemovedBytes = 0
            }
        }
        return cursor
    }

    private func cursorLineIsPartial(_ terminal: Terminal) -> Bool {
        guard let line = terminal.getScrollInvariantLine(row: absoluteCursorRow(terminal)) else { return false }
        return line.isWrapped || line.getTrimmedLength() > 0
    }

    private func visibleCursorLine(_ terminal: Terminal) -> Data {
        text(of: terminal.getScrollInvariantLine(row: absoluteCursorRow(terminal)), in: terminal)
    }

    private func text(of line: BufferLine?, in terminal: Terminal) -> Data {
        guard let line else { return Data() }
        let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true,
            characterProvider: { terminal.getCharacter(for: $0) })
            .replacingOccurrences(of: "\0", with: " ")
        return Data(text.utf8)
    }

    /// yDisp is the user's scroll position, not the live cursor's buffer base.
    /// Find buffer length using public APIs so manual scrollback cannot redirect logging.
    private func absoluteCursorRow(_ terminal: Terminal) -> Int {
        var low = terminal.rows
        var high = terminal.buffer.getCorrectBufferLength(terminal.rows)
        // Most feeds keep the same length. Check both edges before using the hint,
        // including after resizing, scrollback trimming and buffer switches.
        if cachedBufferLength >= low, cachedBufferLength <= high,
           terminal.bufferLine(atRow: cachedBufferLength - 1) != nil {
            if terminal.bufferLine(atRow: cachedBufferLength) == nil {
                return terminal.buffer.totalLinesTrimmed + cachedBufferLength - low + terminal.buffer.y
            }
            low = min(high, cachedBufferLength + 1)
            if terminal.bufferLine(atRow: low) == nil { high = low }
        }
        while low < high {
            let middle = low + (high - low) / 2
            if terminal.bufferLine(atRow: middle) == nil { high = middle }
            else { low = middle + 1 }
        }
        cachedBufferLength = low
        return terminal.buffer.totalLinesTrimmed + max(0, low - terminal.rows) + terminal.buffer.y
    }
}
