import Foundation

/// Finds feed boundaries only; SwiftTerm still interprets every byte. In particular,
/// a cursor movement must be observed before subsequent printable text/newlines.
/// State survives packet boundaries without retaining an unbounded control string.
struct TerminalFeedBoundaries {
    private enum State { case text, escape, intermediate, csi, string, stringEscape }
    private var state = State.text
    private var remainingUTF8Bytes = 0
    var hasPartialScalar: Bool { remainingUTF8Bytes > 0 }

    mutating func segments(_ bytes: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        var result: [ArraySlice<UInt8>] = []
        scan(bytes) { result.append(bytes[$0]) }
        return result
    }

    /// During a pause only the parser boundary at the end of the batch matters.
    mutating func track(_ bytes: ArraySlice<UInt8>) {
        scan(bytes) { _ in }
    }

    private mutating func scan(_ bytes: ArraySlice<UInt8>, emit: (Range<Int>) -> Void) {
        var start = bytes.startIndex
        for index in bytes.indices {
            let byte = bytes[index]
            var complete = false
            switch state {
            case .text:
                if byte >= 0x80 || remainingUTF8Bytes > 0 {
                    switch byte {
                    case 0x80...0xbf: remainingUTF8Bytes = max(0, remainingUTF8Bytes - 1)
                    case 0xc2...0xdf: remainingUTF8Bytes = 1
                    case 0xe0...0xef: remainingUTF8Bytes = 2
                    case 0xf0...0xf4: remainingUTF8Bytes = 3
                    default: remainingUTF8Bytes = 0
                    }
                }
                if byte < 0x20 || byte == 0x7f {
                    if start < index { emit(start..<index) }
                    start = index
                    if byte == 0x1b { state = .escape }
                    else { complete = true }
                }
            case .escape:
                switch byte {
                case 0x5b: state = .csi
                case 0x5d, 0x50, 0x5f, 0x5e, 0x58: state = .string
                case 0x20...0x2f: state = .intermediate
                case 0x1b: break
                default: complete = true
                }
            case .intermediate:
                if byte >= 0x30 && byte <= 0x7e { complete = true }
            case .csi:
                if byte >= 0x40 && byte <= 0x7e { complete = true }
                else if byte == 0x1b { state = .escape }
            case .string:
                if byte == 0x07 { complete = true }
                else if byte == 0x1b { state = .stringEscape }
            case .stringEscape:
                if byte == 0x5c { complete = true }
                else if byte != 0x1b { state = .string }
            }
            if complete {
                emit(start..<(index + 1)); start = index + 1; state = .text
            }
        }
        if start < bytes.endIndex { emit(start..<bytes.endIndex) }
    }
}
