import Foundation

/// One-line, unambiguous display for untrusted remote names and paths. A literal
/// backslash is escaped too, so it cannot imitate an escaped control byte.
public enum SFTPBrowserText {
    public static func display(_ bytes: Data) -> String {
        guard let string = String(data: bytes, encoding: .utf8) else {
            return bytes.map { byte in
                if byte == 92 { return "\\\\" }
                if (32...126).contains(byte) { return String(Unicode.Scalar(byte)) }
                return String(format: "\\x%02X", byte)
            }.joined()
        }
        return string.unicodeScalars.map { scalar in
            if scalar.value == 92 { return "\\\\" }
            // Joining characters are needed for emoji and connected scripts;
            // bidi controls and the remaining invisible formats stay escaped.
            if scalar.value == 0x200c || scalar.value == 0x200d { return String(scalar) }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                return scalar.value <= 255 ? String(format: "\\x%02X", scalar.value)
                    : "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            default: return String(scalar)
            }
        }.joined()
    }

    /// Use the same mapping for a file selected in the browser and one found inside a folder.
    public static func downloadName(_ raw: Data) -> String {
        let name = display(raw)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.utf8.count <= 255 else { return "download-" + UUID().uuidString }
        return name
    }
}
