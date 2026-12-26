import Foundation

/// A reply on the control connection of FTP, by RFC 959 §4.2.
struct FTPReply: Equatable, Sendable {
    let code: Int
    /// The text without the codes, one line for each line of the reply.
    let text: String

    /// Takes the first reply off `buffer`, or returns nil until all of it is there. A line that belongs to no
    /// reply is dropped.
    static func next(in buffer: inout Data) -> FTPReply? {
        var lines: [String] = []
        var rest = buffer[...]
        while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: rest[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
            rest = rest[rest.index(after: end)...]
            let code = line.prefix(3)
            let mark = line.dropFirst(3).first
            if lines.isEmpty {
                guard code.utf8.count == 3, Int(code) != nil else { continue }
                lines.append(line)
                if mark == "-" { continue }
            } else {
                lines.append(line)
                guard code == lines[0].prefix(3), mark != "-" else { continue }
            }
            buffer = Data(rest)
            // The lines between the first and the last need no code.
            let text = lines.map { $0.hasPrefix(lines[0].prefix(3)) ? String($0.dropFirst(4)) : $0 }
            return FTPReply(code: Int(lines[0].prefix(3)) ?? 0, text: text.joined(separator: "\n"))
        }
        return nil
    }

    var isPositive: Bool { (200..<300).contains(code) }

    /// The port of the data connection. RFC 2428 §3 writes `(|||port|)`, and RFC 959 six numbers of which the
    /// last two are the port. The address in the latter is often wrong behind a router, so nothing reads it.
    var dataPort: Int? {
        switch code {
        case 229:
            guard let open = text.firstIndex(of: "(") else { return nil }
            let fields = text[text.index(after: open)...].split(
                separator: "|",
                omittingEmptySubsequences: false
            )
            return fields.count > 3 ? Int(fields[3]) : nil
        case 227:
            let numbers = text.split { !$0.isNumber }.suffix(6).compactMap { Int($0) }
            return numbers.count == 6 ? numbers[4] << 8 | numbers[5] : nil
        default: return nil
        }
    }

    /// The path quoted in a `257` reply (RFC 959 §4.1.2), with doubled quotes (`""`) unescaped to `"`.
    var directoryPath: Data? {
        guard code == 257 else { return nil }
        let quote = UInt8(ascii: "\"")
        let bytes = Array(text.utf8)
        guard let start = bytes.firstIndex(of: quote) else { return nil }
        var result: [UInt8] = []
        var index = start + 1
        while index < bytes.count {
            let byte = bytes[index]
            if byte == quote {
                if index + 1 < bytes.count, bytes[index + 1] == quote {
                    result.append(quote)
                    index += 2
                    continue
                }
                return Data(result)
            }
            result.append(byte)
            index += 1
        }
        return nil
    }

    /// User-info key carrying the numeric FTP reply code on errors created from a server reply.
    static let codeUserInfoKey = "FTPReplyCode"

    /// The refusal as an error that shows the server's words.
    var error: URLError {
        let lower = text.lowercased()
        let isPermissionRefusal =
            (code == 550 || code == 553)
            && (lower.contains("permission") || lower.contains("denied")
                || lower.contains("not allowed") || lower.contains("forbidden")
                || lower.contains("read-only") || lower.contains("read only")
                || lower.contains("not permitted") || lower.contains("refused"))
        let reason: URLError.Code =
            switch code {
            case 421: .networkConnectionLost
            case _ where isPermissionRefusal: .noPermissionsToReadFile
            case 450, 550, 553: .fileDoesNotExist
            default: .badServerResponse
            }
        return URLError(
            reason,
            userInfo: [
                NSLocalizedDescriptionKey: text,
                Self.codeUserInfoKey: code,
            ]
        )
    }

    /// True when this reply means the requested path does not exist (as opposed to permission refused).
    var isNotFound: Bool {
        guard code == 550 || code == 553 || code == 450 else { return false }
        let lower = text.lowercased()
        return lower.contains("no such") || lower.contains("not found")
            || lower.contains("does not exist") || lower.contains("nonexistent")
    }

    /// True when the server refused this action for permissions, policy, or lack of support.
    var isActionRefusal: Bool {
        if code == 500 || code == 502 || code == 504 || code == 530 || code == 532 { return true }
        guard code == 550 || code == 553 else { return false }
        return !isNotFound
    }
}
