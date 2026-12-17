import Darwin
import Foundation

/// Low-level terminal I/O abstraction so `LineEditor` can run on a real POSIX TTY
/// or against deterministic in-memory streams in unit tests.
public protocol TerminalIO: AnyObject {
    /// Reads the next raw byte from input, or `nil` on EOF.
    func readByte() -> UInt8?
    /// Writes UTF-8 text directly to output.
    func write(_ text: String)
    /// Current terminal width in columns.
    var terminalWidth: Int { get }
    /// Executes `body` with the terminal configured in raw mode, always restoring state on exit.
    func withRawMode<T>(_ body: () throws -> T) rethrows -> T
}

/// POSIX `termios`-backed terminal implementation for interactive TTY sessions.
public final class POSIXTerminal: TerminalIO {
    private let inputFD: Int32
    private let outputFD: Int32

    public init(inputFD: Int32 = STDIN_FILENO, outputFD: Int32 = STDOUT_FILENO) {
        self.inputFD = inputFD
        self.outputFD = outputFD
    }

    public var terminalWidth: Int {
        var size = winsize()
        if ioctl(outputFD, TIOCGWINSZ, &size) == 0, size.ws_col > 0 {
            return Int(size.ws_col)
        }
        return 80
    }

    public func readByte() -> UInt8? {
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(inputFD, &byte, 1)
            if count == 1 { return byte }
            if count == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
    }

    public func write(_ text: String) {
        guard !text.isEmpty else { return }
        var bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeMutableBufferPointer { buffer in
                Darwin.write(outputFD, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    public func withRawMode<T>(_ body: () throws -> T) rethrows -> T {
        var original = termios()
        guard tcgetattr(inputFD, &original) == 0 else {
            return try body()
        }
        var raw = original
        raw.c_iflag &= ~UInt(BRKINT | ICRNL | INPCK | ISTRIP | IXON)
        raw.c_cflag |= UInt(CS8)
        raw.c_lflag &= ~UInt(ECHO | ICANON | IEXTEN | ISIG)
        withUnsafeMutablePointer(to: &raw.c_cc) { pointer in
            pointer.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
            }
        }
        _ = tcsetattr(inputFD, TCSANOW, &raw)
        // Enable bracketed paste so multi-line or rapid pastes arrive intact.
        write("\u{1B}[?2004h")
        defer {
            write("\u{1B}[?2004l")
            _ = tcsetattr(inputFD, TCSANOW, &original)
        }
        return try body()
    }
}
