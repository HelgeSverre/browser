import Foundation

/// A harmless file that answers a blocked request, so that a page waiting for it carries on.
package struct StandIn: Equatable, Sendable {
    package let name: String
    package let mimeType: String
    package let data: Data

    /// Accepts the names that uBlock Origin and Adblock Plus lists use.
    package init?(named name: String) {
        let name = Self.aliases[name] ?? name
        guard let file = Self.files[name] else { return nil }
        self.name = name
        mimeType = file.mimeType
        data = file.data
    }

    private static let aliases = [
        "1x1-transparent.gif": "1x1.gif", "2x2-transparent.png": "2x2.png",
        "3x2-transparent.png": "3x2.png", "32x32-transparent.png": "32x32.png",
        "noopmp3-0.1s": "noop-0.1s.mp3", "abp-resource:blank-mp3": "noop-0.1s.mp3",
        "noopmp4-1s": "noop-1s.mp4", "abp-resource:blank-mp4": "noop-1s.mp4",
        "noopframe": "noop.html", "abp-resource:blank-html": "noop.html",
        "noopjs": "noop.js", "abp-resource:blank-js": "noop.js",
        "noopcss": "noop.css", "abp-resource:blank-css": "noop.css",
        "noopjson": "noop.json", "nooptext": "noop.txt", "abp-resource:blank-text": "noop.txt",
        "abp-resource:1x1-transparent-gif": "1x1.gif", "abp-resource:2x2-transparent-png": "2x2.png",
        "abp-resource:3x2-transparent-png": "3x2.png", "abp-resource:32x32-transparent-png": "32x32.png",
        "noopvast-2.0": "noop-vast2.xml", "noopvast-3.0": "noop-vast3.xml",
        "noopvast-4.0": "noop-vast4.xml", "noopvmap-1.0": "noop-vmap1.xml",
        "noop-vmap1.0.xml": "noop-vmap1.xml",
    ]

    private static let files: [String: (mimeType: String, data: Data)] = [
        "noop.js": ("text/javascript", Data("(function() {})();".utf8)),
        "noop.txt": ("text/plain", Data()),
        "empty": ("text/plain", Data()),
        "noop.css": ("text/css", Data()),
        "noop.html": ("text/html", Data("<!DOCTYPE html><title></title>".utf8)),
        "noop.json": ("application/json", Data("{}".utf8)),
        "1x1.gif": ("image/gif", base64("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")),
        "2x2.png": ("image/png", transparentPNG(width: 2, height: 2)),
        "3x2.png": ("image/png", transparentPNG(width: 3, height: 2)),
        "32x32.png": ("image/png", transparentPNG(width: 32, height: 32)),
        "noop-0.1s.mp3": ("audio/mpeg", silence(frames: 4)),
        "noop-0.5s.mp3": ("audio/mpeg", silence(frames: 20)),
        "noop-1s.mp4": ("video/mp4", base64(blackVideo)),
        "noop-vast2.xml": ("text/xml", Data(#"<VAST version="2.0"></VAST>"#.utf8)),
        "noop-vast3.xml": ("text/xml", Data(#"<VAST version="3.0"></VAST>"#.utf8)),
        "noop-vast4.xml": ("text/xml", Data(#"<VAST version="4.0"></VAST>"#.utf8)),
        "noop-vmap1.xml": (
            "text/xml",
            Data(
                #"<vmap:VMAP xmlns:vmap="http://www.iab.net/videosuite/vmap" version="1.0"></vmap:VMAP>"#.utf8
            )
        ),
    ]

    private static func base64(_ text: String) -> Data { Data(base64Encoded: text)! }

    /// Each MPEG-1 Layer III frame at 32 kbit/s and 44.1 kHz holds 26 ms. With no data after its
    /// header, a frame decodes to silence.
    private static func silence(frames: Int) -> Data {
        let frame = Data([0xFF, 0xFB, 0x10, 0xC4]) + Data(count: 100)
        return (0..<frames).reduce(into: Data()) { data, _ in data += frame }
    }

    private static func transparentPNG(width: UInt8, height: UInt8) -> Data {
        // One filter byte and one bit for each pixel of a palette with a single transparent entry.
        let row = [UInt8](repeating: 0, count: 1 + (Int(width) + 7) / 8)
        let pixels = [[UInt8]](repeating: row, count: Int(height)).flatMap { $0 }
        let count = UInt16(pixels.count)
        // A stored deflate block needs no compressor.
        var stream = Data([0x78, 0x01, 0x01, UInt8(count & 0xFF), UInt8(count >> 8)])
        stream += [UInt8(~count & 0xFF), UInt8(~count >> 8)] + pixels
        stream += bigEndian(adler32(pixels))
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            + chunk("IHDR", Data([0, 0, 0, width, 0, 0, 0, height, 1, 3, 0, 0, 0]))
            + chunk("PLTE", Data([0, 0, 0])) + chunk("tRNS", Data([0]))
            + chunk("IDAT", stream) + chunk("IEND", Data())
    }

    private static func chunk(_ type: String, _ body: Data) -> Data {
        let content = Data(type.utf8) + body
        return bigEndian(UInt32(body.count)) + content + bigEndian(crc32(content))
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { crc, _ in crc >> 1 ^ (crc & 1 == 1 ? 0xEDB8_8320 : 0) }
        }
    }

    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var low: UInt32 = 1
        var high: UInt32 = 0
        for byte in bytes {
            low = (low + UInt32(byte)) % 65521
            high = (high + low) % 65521
        }
        return high << 16 | low
    }

    /// One second of black at 16 by 16 pixels, H.264.
    private static let blackVideo = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMMbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAA\
        AQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\
        AAAAAgAAAlt0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAA\
        AAAAAAABAAAAAAAAAAAAAAAAAABAAAAAABAAAAAQAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAHT\
        bWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl\
        b0hhbmRsZXIAAAABfm1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAA\
        AQAAAT5zdGJsAAAAvnN0c2QAAAAAAAAAAQAAAK5hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAABAAEABIAAAASAAAAAAA\
        AAABDExhdmMgbGlieDI2NAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAANGF2Y0MBZAAK/+EAF2dkAAqs2V7ARAAAAwAEAAAD\
        ABA8SJZYAQAGaOvjyyLA/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAABaAAAAAAAAAABhzdHRzAAAAAAAAAAEA\
        AAACAAAgAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAACAAAAAQAAABxzdHN6AAAAAAAAAAAA\
        AAACAAACxAAAAAwAAAAUc3RjbwAAAAAAAAABAAADPAAAAD11ZHRhAAAANW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJh\
        cHBsAAAAAAAAAAAAAAAACGlsc3QAAAAIZnJlZQAAAthtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3Jl\
        IDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6\
        Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFs\
        eXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3Jhbmdl\
        PTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hy\
        b21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVj\
        aW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHly\
        YW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50\
        PTI1MCBrZXlpbnRfbWluPTIgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0\
        cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MTox\
        LjAwAIAAAAAPZYiEABT//vfHT8Cm6twnAAAACEGaIWxBL/7g
        """
}
