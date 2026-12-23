import Foundation
import Security
import Testing

@testable import Networking

struct TLSRecordEndTests {
    private static func record(_ type: UInt8, _ length: Int) -> [UInt8] {
        [type, 3, 3, UInt8(length >> 8), UInt8(length & 0xFF)] + [UInt8](repeating: 23, count: length)
    }

    /// The type and length of a `close_notify` alert differ between the versions.
    @Test(arguments: [
        (tls_protocol_version_t.TLSv13, record(23, 300) + record(23, 19), true),
        (.TLSv13, record(23, 300), false),
        (.TLSv13, record(23, 19) + record(23, 300), false),
        (.TLSv13, record(23, 300) + record(23, 19).dropLast(), false),
        (.TLSv12, record(23, 300) + record(21, 26), true),
        (.TLSv12, record(23, 300) + record(23, 19), false),
        (.TLSv12, [], false),
    ])
    func onlyAWholeAlertMarksTheEnd(version: tls_protocol_version_t, bytes: [UInt8], isMarked: Bool) {
        // The bytes arrive in portions of any size.
        for size in [1, 7, 1024] {
            let end = TLSRecordEnd()
            for start in stride(from: 0, to: bytes.count, by: size) {
                bytes[start..<min(start + size, bytes.count)].withUnsafeBytes { end.observe($0) }
            }
            #expect(end.isMarked(over: version) == isMarked)
        }
    }
}
