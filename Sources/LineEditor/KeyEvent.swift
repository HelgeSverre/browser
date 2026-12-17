import Foundation

/// Decoded terminal input events produced from a raw byte stream.
public enum KeyEvent: Equatable, Sendable {
    case character(Character)
    case paste(String)
    case enter
    case tab
    case backspace
    case delete
    case left
    case right
    case up
    case down
    case wordLeft
    case wordRight
    case home
    case end
    case ctrlA
    case ctrlC
    case ctrlD
    case ctrlE
    case ctrlK
    case ctrlL
    case ctrlU
    case ctrlW
    case altBackspace
    case altD
    case eof
    case unknown
}

/// Decodes raw terminal bytes (UTF-8, control codes, CSI/SS3 escape sequences, bracketed paste).
public struct KeyDecoder {
    public init() {}

    public func nextEvent(from terminal: any TerminalIO) -> KeyEvent {
        guard let first = terminal.readByte() else { return .eof }
        switch first {
        case 0x01: return .ctrlA
        case 0x02: return .left  // Ctrl-B
        case 0x03: return .ctrlC
        case 0x04: return .ctrlD
        case 0x05: return .ctrlE
        case 0x06: return .right  // Ctrl-F
        case 0x08: return .backspace
        case 0x09: return .tab
        case 0x0A, 0x0D: return .enter
        case 0x0B: return .ctrlK
        case 0x0C: return .ctrlL
        case 0x0E: return .down  // Ctrl-N
        case 0x10: return .up  // Ctrl-P
        case 0x15: return .ctrlU
        case 0x17: return .ctrlW
        case 0x7F: return .backspace
        case 0x1B: return decodeEscape(from: terminal)
        default:
            if first < 0x20 { return .unknown }
            return decodeUTF8(first: first, from: terminal)
        }
    }

    private func decodeEscape(from terminal: any TerminalIO) -> KeyEvent {
        guard let second = terminal.readByte() else { return .unknown }
        switch second {
        case UInt8(ascii: "["):
            return decodeCSI(from: terminal)
        case UInt8(ascii: "O"):
            guard let third = terminal.readByte() else { return .unknown }
            switch third {
            case UInt8(ascii: "A"): return .up
            case UInt8(ascii: "B"): return .down
            case UInt8(ascii: "C"): return .right
            case UInt8(ascii: "D"): return .left
            case UInt8(ascii: "H"): return .home
            case UInt8(ascii: "F"): return .end
            default: return .unknown
            }
        case UInt8(ascii: "b"), UInt8(ascii: "B"):
            return .wordLeft
        case UInt8(ascii: "f"), UInt8(ascii: "F"):
            return .wordRight
        case UInt8(ascii: "d"), UInt8(ascii: "D"):
            return .altD
        case 0x7F, 0x08:
            return .altBackspace
        default:
            return .unknown
        }
    }

    private func decodeCSI(from terminal: any TerminalIO) -> KeyEvent {
        var params: [UInt8] = []
        while let byte = terminal.readByte() {
            if byte >= 0x40, byte <= 0x7E {
                let paramString = String(decoding: params, as: UTF8.self)
                return mapCSI(params: paramString, final: byte, terminal: terminal)
            }
            if params.count < 32 {
                params.append(byte)
            }
        }
        return .unknown
    }

    private func mapCSI(params: String, final: UInt8, terminal: any TerminalIO) -> KeyEvent {
        switch final {
        case UInt8(ascii: "A"): return .up
        case UInt8(ascii: "B"): return .down
        case UInt8(ascii: "C"):
            return isWordModifier(params) ? .wordRight : .right
        case UInt8(ascii: "D"):
            return isWordModifier(params) ? .wordLeft : .left
        case UInt8(ascii: "H"): return .home
        case UInt8(ascii: "F"): return .end
        case UInt8(ascii: "~"):
            switch params {
            case "1", "7": return .home
            case "3": return .delete
            case "4", "8": return .end
            case "200": return readBracketedPaste(from: terminal)
            default: return .unknown
            }
        default:
            return .unknown
        }
    }

    private func isWordModifier(_ params: String) -> Bool {
        params == "1;3" || params == "1;5" || params == "1;9" || params == "5"
    }

    private func readBracketedPaste(from terminal: any TerminalIO) -> KeyEvent {
        let endMarker: [UInt8] = [
            0x1B, UInt8(ascii: "["), UInt8(ascii: "2"), UInt8(ascii: "0"), UInt8(ascii: "1"),
            UInt8(ascii: "~"),
        ]
        var bytes: [UInt8] = []
        while let byte = terminal.readByte() {
            bytes.append(byte)
            if bytes.count >= endMarker.count, bytes.suffix(endMarker.count).elementsEqual(endMarker) {
                bytes.removeLast(endMarker.count)
                break
            }
        }
        let text = String(decoding: bytes, as: UTF8.self)
        return .paste(text)
    }

    private func decodeUTF8(first: UInt8, from terminal: any TerminalIO) -> KeyEvent {
        let expectedLength: Int
        if first & 0x80 == 0 {
            expectedLength = 1
        } else if first & 0xE0 == 0xC0 {
            expectedLength = 2
        } else if first & 0xF0 == 0xE0 {
            expectedLength = 3
        } else if first & 0xF8 == 0xF0 {
            expectedLength = 4
        } else {
            return .unknown
        }
        var bytes = [first]
        for _ in 1..<expectedLength {
            guard let next = terminal.readByte() else { return .unknown }
            bytes.append(next)
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8), let ch = decoded.first else {
            return .unknown
        }
        return .character(ch)
    }
}
