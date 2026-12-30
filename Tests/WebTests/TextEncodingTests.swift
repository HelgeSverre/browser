import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("TextEncoding")
struct TextEncodingTests {

    @Test func malformedSequencesPreserveASCIIDelimitersAndRecover() throws {
        let result = try evaluateString(
            """
            (() => {
                const loose = new TextDecoder("shift_jis");
                const strict = new TextDecoder("gbk", {fatal:true});
                let error;
                try { strict.decode(new Uint8Array([0x81])); } catch (e) { error=e.name; }
                return [
                    loose.decode(new Uint8Array([0x82,0x22,0x00,0x82])),
                    error, strict.decode(new Uint8Array([0x41])),
                    new TextDecoder("gb18030").decode(new Uint8Array([0x81,0x30,0x81,0x20]))
                ].join("|");
            })()
            """
        )
        #expect(result == "�\"\0�|TypeError|A|�0� ")
    }

    @Test func fatalStreamErrorsResetTheDecoderAfterArgumentConversion() throws {
        let result = try evaluateString(
            """
            (() => {
                const d = new TextDecoder("iso-2022-jp", {fatal: true});
                const chunk = (...bytes) => d.decode(Uint8Array.of(...bytes), {stream: true});
                chunk(27, 40, 74); // Enter Roman mode, where byte 92 means the yen sign.
                try { d.decode({}); } catch {}
                const before = chunk(92);
                let error;
                try { chunk(0x80); } catch (e) { error = e.name; }
                const after = chunk(92);
                const utf = new TextDecoder("utf-8", {fatal: true});
                utf.decode(Uint8Array.of(65), {stream: true});
                try { utf.decode(Uint8Array.of(255), {stream: true}); } catch {}
                const fresh = utf.decode(Uint8Array.of(239, 187, 191, 66));
                return [before, error, after.charCodeAt(0), fresh].join("|");
            })()
            """
        )
        #expect(result == "¥|TypeError|92|B")
    }

    @Test func documentEncodingSelectionAndQueryFallback() throws {
        let url = URL(string: "https://example.org/")!
        let prefix = Data(
            "<!-- <meta charset=gbk> --><meta http-equiv=Content-Type content='text/html; charset=sjis'>".utf8
        )
        func decode(_ bytes: Data, _ label: String? = nil) -> (text: String, encoding: WebTextEncoding) {
            WebTextEncoding.html(
                Response(
                    data: bytes,
                    url: url,
                    status: 200,
                    mimeType: "text/html",
                    headers: label.map { ["content-type": ["text/html;charset=\($0)"]] } ?? [:]
                )
            )
        }
        let unlabelled = decode(Data("café".utf8))
        #expect(unlabelled.encoding == .utf8)
        #expect(unlabelled.text == "café")
        let legacy = Data([0x63, 0x61, 0x66, 0xE9])
        let malformed = decode(legacy)
        #expect(malformed.encoding == .utf8)
        #expect(malformed.text == "caf\u{FFFD}")
        #expect(decode(legacy, "windows-1252").text == "café")

        let declared = decode(prefix + [0x82, 0xA0])
        #expect(declared.text.hasSuffix("あ"))
        #expect(decode(prefix + [0xB0, 0xA1], "euc-kr").text.hasSuffix("가"))
        #expect(decode(Data([0xEF, 0xBB, 0xBF, 0x41]), "big5").text == "A")
        let target = URLRecord.parse("https://example.org/あ?あ🥥#あ", encoding: declared.encoding)
        #expect(target?.href == "https://example.org/%E3%81%82?%82%A0%26%23129381%3B#%E3%81%82")
        #expect(URLRecord.parse("ws://example.org/?あ", encoding: declared.encoding)?.query == "%E3%81%82")
    }

    @Test func documentEncodingPrescanUsesBytesInsteadOfHTMLTokenization() throws {
        func decode(_ markup: String, _ bytes: [UInt8] = []) -> (text: String, encoding: WebTextEncoding) {
            WebTextEncoding.html(
                Response(
                    data: Data(markup.utf8) + bytes,
                    url: URL(string: "https://example.org/")!,
                    status: 200,
                    mimeType: "text/html"
                )
            )
        }

        let rawText = decode("<script><meta charset=shift_jis></script>", [0x82, 0xA0])
        #expect(rawText.encoding == .multibyte(.shiftJIS))
        #expect(rawText.text.hasSuffix("あ"))

        let shortComment = decode("<!--><meta charset=shift_jis>", [0x82, 0xA0])
        #expect(shortComment.encoding == .multibyte(.shiftJIS))
        #expect(shortComment.text.hasSuffix("あ"))

        let longComment = decode("<!---><meta charset=shift_jis>", [0x82, 0xA0])
        #expect(longComment.encoding == .multibyte(.shiftJIS))
        #expect(longComment.text.hasSuffix("あ"))

        let quoted = decode("<div title=\"> <meta charset=shift_jis>\"><meta charset=gbk>", [0xD6, 0xD0])
        #expect(quoted.encoding == .multibyte(.gbk))
        #expect(quoted.text.hasSuffix("中"))

        let endTag = decode("</div title=\"> <meta charset=shift_jis>\"><meta charset=gbk>", [0xD6, 0xD0])
        #expect(endTag.encoding == .multibyte(.gbk))
        #expect(endTag.text.hasSuffix("中"))

        for prefix in ["<!", "<?", "</"] {
            let ignoredMarkup = decode(
                "\(prefix) fake <meta charset=shift_jis>><meta charset=gbk>",
                [0xD6, 0xD0]
            )
            #expect(ignoredMarkup.encoding == .multibyte(.gbk))
            #expect(ignoredMarkup.text.hasSuffix("中"))
        }

        let xml = decode("<?xml version='1.0' encoding\u{000B} =\u{000C}'shift_jis'?><title>", [0x82, 0xA0])
        #expect(xml.encoding == .multibyte(.shiftJIS))
        #expect(xml.text.hasSuffix("あ"))

        let truncated = decode("<meta charset=shift_jis")
        #expect(truncated.encoding == .utf8)
    }

    @Test(arguments: [
        ("sjis", "130,160", "あ"), ("euc-jp", "164,162", "あ"),
        ("ks_c_5601-1987", "176,161", "가"), ("big5", "164,64", "一"),
        ("gbk", "214,208", "中"), ("gb18030", "144,48,129,48", "𐀀"),
        ("iso-2022-jp", "27,36,66,36,34,27,40,66", "あ"), ("utf-16", "65,0", "A"),
    ])
    func decodesIncrementalSequences(label: String, bytes: String, expected: String) throws {
        let result = try evaluateString(
            """
            (() => {
                const d = new TextDecoder(label(), {fatal:true});
                let text = "";
                for (const b of [\(bytes)]) text += d.decode(new Uint8Array([b]), {stream:true});
                return text + d.decode();
            })()
            """,
            label: label
        )
        #expect(result == expected)
    }
    private func evaluateString(_ script: String, label: String? = nil) throws -> String {
        let context = JSContext()
        let installer = TextEncodingInstaller(context: context)
        defer { withExtendedLifetime(installer) { context.invalidate() } }
        if let label {
            context.setHostFunction("label") { _ in .string(label) }
        }
        let value = try context.evaluate(script)
        guard case .string(let text) = value else {
            Issue.record("Expected string JSValue, got \(value)")
            return ""
        }
        return text.description
    }

    @Test(
        arguments: [
            ("ascii", "windows-1252"),
            ("us-ascii", "windows-1252"),
            ("  \t\n\u{C}\rASCII\r\n ", "windows-1252"),
            ("ansi_x3.4-1968", "windows-1252"),
            ("cp1252", "windows-1252"),
            ("x-cp1252", "windows-1252"),
            ("cp819", "windows-1252"),
            ("ibm819", "windows-1252"),
            ("iso-8859-1", "windows-1252"),
            ("iso8859-1", "windows-1252"),
            ("iso88591", "windows-1252"),
            ("iso_8859-1", "windows-1252"),
            ("iso_8859-1:1987", "windows-1252"),
            ("iso-ir-100", "windows-1252"),
            ("l1", "windows-1252"),
            ("latin1", "windows-1252"),
            ("csisolatin1", "windows-1252"),
            ("WINDOWS-1252", "windows-1252"),
            ("866", "ibm866"),
            ("latin2", "iso-8859-2"),
            ("latin3", "iso-8859-3"),
            ("latin4", "iso-8859-4"),
            ("cyrillic", "iso-8859-5"),
            ("arabic", "iso-8859-6"),
            ("greek", "iso-8859-7"),
            ("visual", "iso-8859-8"),
            ("logical", "iso-8859-8-i"),
            ("latin6", "iso-8859-10"),
            ("iso885913", "iso-8859-13"),
            ("iso885914", "iso-8859-14"),
            ("l9", "iso-8859-15"),
            ("ISO-8859-16", "iso-8859-16"),
            ("koi", "koi8-r"),
            ("koi8-ru", "koi8-u"),
            ("mac", "macintosh"),
            ("dos-874", "windows-874"),
            ("tis-620", "windows-874"),
            ("cp1250", "windows-1250"),
            ("cp1251", "windows-1251"),
            ("cp1253", "windows-1253"),
            ("latin5", "windows-1254"),
            ("iso-8859-9", "windows-1254"),
            ("cp1255", "windows-1255"),
            ("cp1256", "windows-1256"),
            ("cp1257", "windows-1257"),
            ("cp1258", "windows-1258"),
            ("x-mac-ukrainian", "x-mac-cyrillic"),
            ("X-User-Defined", "x-user-defined"),
        ] as [(String, String)]
    )
    func singleByteLabelsNormalizeToCanonicalNames(label: String, expected: String) throws {
        let encoding = try evaluateString("new TextDecoder(label()).encoding", label: label)
        #expect(encoding == expected)
    }

    @Test(
        arguments: [
            "",
            "   ",
            "unknown-encoding",
            "replacement",
            "iso-2022-kr",
            "\u{000B}latin1",
            "latin1\u{00A0}",
            "\u{212A}oi8-r",
        ]
    )
    func unsupportedAndNonASCIILabelsThrowRangeError(label: String) throws {
        let result = try evaluateString(
            """
            (() => {
              try {
                return new TextDecoder(label()).encoding;
              } catch (error) {
                return error instanceof RangeError ? error.name : "wrong:" + error.name;
              }
            })()
            """,
            label: label
        )
        #expect(result == "RangeError")
    }

    @Test func windows1252DecodesUpperControlsPerWHATWGIndex() throws {
        let result = try evaluateString(
            """
            (() => {
              const bytes = new Uint8Array([
                0x41, 0x80, 0x81, 0x8D, 0x8F, 0x90, 0x93, 0x94, 0x99, 0x9D, 0x9F, 0xE9
              ]);
              const fromAscii = new TextDecoder("ascii").decode(bytes);
              const fromLatin1 = new TextDecoder("latin1").decode(bytes);
              return [
                fromAscii === fromLatin1,
                Array.from(fromAscii, ch => ch.codePointAt(0).toString(16)).join(",")
              ].join("|");
            })()
            """
        )
        #expect(result == "true|41,20ac,81,8d,8f,90,201c,201d,2122,9d,178,e9")
    }

    @Test func unmappedBytesRespectFatalModeAndRecover() throws {
        let result = try evaluateString(
            """
            (() => {
              const replacement1253 = new TextDecoder("windows-1253").decode(
                new Uint8Array([0x80, 0xAA, 0xC1, 0xD2, 0xFF])
              );
              const replacement1257 = new TextDecoder("windows-1257").decode(
                new Uint8Array([0xA1, 0xA5, 0x80])
              );
              const replacement874 = new TextDecoder("dos-874").decode(
                new Uint8Array([0x80, 0xA1, 0xDB])
              );
              const fatal = new TextDecoder("windows-1253", { fatal: true });
              let errName = "";
              try {
                fatal.decode(new Uint8Array([0x41, 0xAA]), { stream: true });
              } catch (error) {
                errName = error instanceof TypeError ? error.name : "wrong:" + error.name;
              }
              const recovered = fatal.decode(new Uint8Array([0xC1]));
              return [
                replacement1253,
                replacement1257,
                replacement874,
                errName,
                recovered
              ].join("|");
            })()
            """
        )
        #expect(result == "€\u{FFFD}Α\u{FFFD}\u{FFFD}|\u{FFFD}\u{FFFD}€|€ก\u{FFFD}|TypeError|Α")
    }

    @Test func singleByteDecodersCoverDistinctTablesAndXUserDefined() throws {
        let result = try evaluateString(
            """
            (() => {
              const iso8 = new TextDecoder("visual");
              const iso8i = new TextDecoder("logical");
              const hebrew = new Uint8Array([0xE0, 0xA1]);
              const userDefined = new TextDecoder("x-user-defined").decode(
                new Uint8Array([0x41, 0x80, 0xFF])
              );
              return [
                new TextDecoder("iso-8859-2").decode(new Uint8Array([0xB1])),
                iso8.encoding,
                iso8i.encoding,
                iso8.decode(hebrew) === iso8i.decode(hebrew),
                iso8.decode(hebrew),
                new TextDecoder("iso-8859-16").decode(new Uint8Array([0xA4])),
                new TextDecoder("koi8-r").decode(new Uint8Array([0xC1])),
                new TextDecoder("koi8-u").decode(new Uint8Array([0xAE, 0xBE])),
                new TextDecoder("macintosh").decode(new Uint8Array([0xDB])),
                new TextDecoder("x-mac-cyrillic").decode(new Uint8Array([0x80])),
                Array.from(userDefined, ch => ch.codePointAt(0).toString(16)).join(",")
              ].join("|");
            })()
            """
        )
        #expect(result == "ą|iso-8859-8|iso-8859-8-i|true|א\u{FFFD}|€|а|ўЎ|€|А|41,f780,f7ff")
    }

    @Test func singleByteDecodersPreserveBOMBytesAndStreamChunks() throws {
        let result = try evaluateString(
            """
            (() => {
              const utf8BOM = new Uint8Array([0xEF, 0xBB, 0xBF, 0x41]);
              const utf16BOM = new Uint8Array([0xFF, 0xFE]);
              const decDefault = new TextDecoder("windows-1252");
              const decIgnore = new TextDecoder("windows-1252", { ignoreBOM: true });
              const c1 = decDefault.decode(utf8BOM.subarray(0, 2), { stream: true });
              const c2 = decDefault.decode(utf8BOM.subarray(2), { stream: true });
              const c3 = decDefault.decode(utf16BOM, { stream: false });
              const c4 = decDefault.decode();
              return [
                decDefault.ignoreBOM,
                decIgnore.ignoreBOM,
                c1 + c2,
                decIgnore.decode(utf8BOM),
                c3,
                c4.length
              ].join("|");
            })()
            """
        )
        #expect(result == "false|true|ï»¿A|ï»¿A|ÿþ|0")
    }

    @Test func workerRealmSupportsSingleByteTextDecoder() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const dec = new TextDecoder("latin1");
            [dec.encoding, dec.decode(new Uint8Array([0x80, 0x99]))].join("|")
            """
        )
        #expect(result == .value("windows-1252|€™"))
    }
}
