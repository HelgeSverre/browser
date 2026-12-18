import Foundation
import Networking
import Testing

@testable import Web

@Suite("Form data body encodings")
struct FormDataCodecTests {
    private func run(_ source: String) async throws -> String {
        let page = Page(
            html: """
                <script>
                  (async () => { \(source) })().then(v => document.title = v, e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func decodesFormEscapesBeforeUTF8AndPreservesOrder() async throws {
        let result = try await run(
            """
            const bytes = new Uint8Array([120, 61, 195, ...new TextEncoder().encode("%A9&&x=+%2B%z&empty")]);
            const headers = {"Content-Type": "application/x-www-form-urlencoded; charset=latin1"};
            return [...await new Response(bytes, {headers}).formData()].flat().join("|");
            """
        )
        #expect(result == "x|é|x| +%z|empty|")
    }

    @Test func parsesMultipartFieldsAndPreservesBinaryFileContents() async throws {
        let result = try await run(
            #"""
            const headers = {"Content-Type": 'multipart/form-data; BOUNDARY="A;b"; boundary=ignored'};
            const body = new Blob([
              '--A;b\r\ncontent-disposition: form-data; name=x\r\nContent-Type: text/plain; charset=latin1\r\n\r\né\r\n',
              '--A;b\r\nContent-Disposition: form-data; name=x; filename="a;b"\r\n\r\n',
              new Uint8Array([0, 255]), '\r\n--A;bX\r\n--A;b--'
            ]);
            const [text, file] = (await new Response(body, {headers}).formData()).getAll("x");
            return [text, file.name, file.type, ...await file.bytes()].join("|");
            """#
        )
        #expect(result == "é|a;b|text/plain|0|255|13|10|45|45|65|59|98|88")
    }

    @Test func rejectsMissingOrIncompleteMultipartDelimitersAndUnnamedParts() async throws {
        let result = try await run(
            #"""
            const start = "--a\r\nContent-Disposition: form-data; name=x\r\n\r\nx\r\n";
            const type = "multipart/form-data; boundary=a";
            if (typeof Response.prototype.formData !== "function") return "missing";
            for (const [body, header] of [[start + "--a--", "multipart/form-data"],
              [start + "--a-", type], [start.replace("; name=x", "") + "--a--", type]]) {
              try { await new Response(body, {headers: {"Content-Type": header}}).formData(); }
              catch (e) { if (e instanceof TypeError) continue; throw e; }
              return "accepted";
            }
            return "rejected";
            """#
        )
        #expect(result == "rejected")
    }

    @Test func normalizesTextButOnlyEscapesFilenames() async throws {
        let result = try await run(
            #"""
            const fields = new FormData();
            fields.append('a\r"', "b\nc");
            fields.append('f', new File(["x\ry"], 'z\n"'));
            fields.append("g", new File([], "\u0301p\\q"));
            const text = await new Response(fields).text();
            const file = (await new Response(fields).formData()).get("g");
            return [text.includes('name="a%0D%0A%22"\r\n\r\nb\r\nc\r\n'),
              text.includes('filename="z%0A%22"\r\nContent-Type: application/octet-stream\r\n\r\nx\ry\r\n'),
              file.name === "\u0301p\\q"].join();
            """#
        )
        #expect(result == "true,true,true")
    }
}
