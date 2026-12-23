import Foundation
import Network
import Synchronization

/// The last TLS record of a connection. Network framework reports the same end whether or not the server
/// sent `close_notify`, so this is read from the encrypted bytes below TLS.
final class TLSRecordEnd: Sendable {
    /// RFC 8446 §5.1. The content types that can carry an alert.
    private enum ContentType {
        static let alert: UInt8 = 21
        static let applicationData: UInt8 = 23
    }

    /// The type and the 16-bit length come around a version that says nothing.
    private static let headerLength = 5
    /// TLS 1.3 hides the type of a record. An alert is two bytes, the hidden type and a 16-byte tag.
    private static let encryptedAlertLength = 19

    private struct State {
        var header: [UInt8] = []
        /// How much of the current record is still to come.
        var remaining = 0
    }

    private let state = Mutex(State())

    func observe(_ bytes: UnsafeRawBufferPointer) {
        state.withLock { state in
            var index = 0
            while index < bytes.count {
                if state.remaining > 0 {
                    let count = min(state.remaining, bytes.count - index)
                    state.remaining -= count
                    index += count
                } else {
                    if state.header.count == Self.headerLength { state.header = [] }
                    state.header.append(bytes[index])
                    index += 1
                    if state.header.count == Self.headerLength {
                        state.remaining = Self.length(state.header)
                    }
                }
            }
        }
    }

    private static func length(_ header: [UInt8]) -> Int { Int(header[3]) << 8 | Int(header[4]) }

    /// Whether the server marked the end. A fatal alert fails the connection instead of ending it.
    func isMarked(over version: tls_protocol_version_t) -> Bool {
        state.withLock { state in
            guard state.header.count == Self.headerLength, state.remaining == 0 else { return false }
            if version == .TLSv13 {
                return state.header[0] == ContentType.applicationData
                    && Self.length(state.header) == Self.encryptedAlertLength
            }
            return state.header[0] == ContentType.alert
        }
    }
}

/// Passes everything through and shows what arrives to a `TLSRecordEnd`. It belongs below TLS.
final class TLSRecordObserver: NWProtocolFramerImplementation {
    static let label = "TLS records"
    private static let definition = NWProtocolFramer.Definition(implementation: TLSRecordObserver.self)
    private static let key = "end"

    static func options(reportingTo end: TLSRecordEnd) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options[key] = end
        return options
    }

    private let end: TLSRecordEnd?

    init(framer: NWProtocolFramer.Instance) { end = framer.options[Self.key] as? TLSRecordEnd }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .ready }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var data = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { buffer, _ in
                guard let buffer else { return 0 }
                data.append(contentsOf: buffer)
                return buffer.count
            }
            guard !data.isEmpty else { return 0 }
            data.withUnsafeBytes { end?.observe($0) }
            framer.deliverInput(data: data, message: .init(instance: framer), isComplete: false)
        }
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {
        do {
            try framer.writeOutputNoCopy(length: messageLength)
        } catch {
            framer.markFailed(error: error as? NWError)
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
