import CryptoKit
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Fetch redirect modes, Subresource Integrity, and keepalive quota", .serialized)
struct FetchRedirectIntegrityKeepaliveTests {
    private let pageURL = URL(string: "https://fetch.example.test/app/index.html")!

    private func runScript(_ script: String, session: BrowserSession) async throws -> String {
        let page = Page(html: "<script>\(script)</script>", url: pageURL)
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != pageURL.absoluteString && !$0.title.isEmpty || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func fetchRedirectFollowManualAndErrorModes() async throws {
        let session = FetchFeatureTransport.session()
        let result = try await runScript(
            #"""
            (async () => {
              // 1. Default / explicit "follow" follows 302 to /final
              const followed = await fetch("/redir");
              const followedText = await followed.text();

              // 2. "manual" returns an opaque-redirect filtered response
              const manual = await fetch("/redir", { redirect: "manual" });
              let headersImmutable = false;
              try { manual.headers.set("x-test", "1"); } catch (e) { headersImmutable = e instanceof TypeError; }
              const manualClone = manual.clone();

              // 3. "manual" on a non-redirect response returns normal basic response
              const manualNormal = await fetch("/final", { redirect: "manual" });
              const manualNormalText = await manualNormal.text();

              // 4. "error" rejects with TypeError on 302 with Location
              let errorRejected = false;
              try {
                await fetch("/redir", { redirect: "error" });
              } catch (e) {
                errorRejected = e instanceof TypeError;
              }

              // 5. "error" on a 302 WITHOUT Location is NOT a redirect and resolves normally
              const noLoc = await fetch("/redir-noloc", { redirect: "error" });

              const checks = [
                followed.status === 200,
                followed.redirected === true,
                followed.url === "https://fetch.example.test/final",
                followedText === "final-payload",
                manual.type === "opaqueredirect",
                manual.status === 0,
                manual.statusText === "",
                manual.url === "",
                manual.ok === false,
                manual.redirected === false,
                manual.body === null,
                [...manual.headers].length === 0,
                manual.headers.get("location") === null,
                headersImmutable,
                manualClone.type === "opaqueredirect" && manualClone.status === 0 && manualClone.body === null,
                manualNormal.type === "basic" && manualNormal.status === 200 && manualNormalText === "final-payload",
                errorRejected,
                noLoc.status === 302 && noLoc.type === "basic",
              ];
              document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            })();
            """#,
            session: session
        )
        #expect(result == "passed")
    }

    @Test func fetchSubresourceIntegrityVerifiesMatchingRejectsMismatchAndOpaque() async throws {
        let session = FetchFeatureTransport.session()
        let payload = Data("verified-body".utf8)
        let sha256 = "sha256-" + Data(SHA256.hash(data: payload)).base64EncodedString()
        let sha384 = "sha384-" + Data(SHA384.hash(data: payload)).base64EncodedString()
        let badSha256 = "sha256-" + Data(SHA256.hash(data: Data("wrong".utf8))).base64EncodedString()
        let badSha512 = "sha512-" + Data(SHA512.hash(data: Data("wrong".utf8))).base64EncodedString()

        let result = try await runScript(
            #"""
            (async () => {
              const ok256 = await fetch("/sri", { integrity: "\#(sha256)" });
              const ok256Text = await ok256.text();

              // ReadableStream reading also works after SRI buffered verification
              const ok384 = await fetch("/sri", { integrity: "\#(sha384)" });
              const reader = ok384.body.getReader();
              let streamed = "";
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                streamed += String.fromCharCode(...value);
              }

              // Mismatch rejects with TypeError
              let mismatchRejected = false;
              try {
                await fetch("/sri", { integrity: "\#(badSha256)" });
              } catch (e) {
                mismatchRejected = e instanceof TypeError;
              }

              // Strongest algorithm (sha512) wins over matching weaker algorithm (sha256)
              let strongestRejected = false;
              try {
                await fetch("/sri", { integrity: "\#(sha256) \#(badSha512)" });
              } catch (e) {
                strongestRejected = e instanceof TypeError;
              }

              // Unknown algorithm alone is ignored per SRI §3.3.3
              const unknownAlg = await fetch("/sri", { integrity: "unknown-notahash" });
              const unknownText = await unknownAlg.text();

              // Opaque (no-cors cross-origin) response rejects with TypeError even if hash matches body
              let opaqueRejected = false;
              try {
                await fetch("https://other.example.test/sri", { mode: "no-cors", integrity: "\#(sha256)" });
              } catch (e) {
                opaqueRejected = e instanceof TypeError;
              }

              // Opaque-redirect (redirect: "manual") rejects with TypeError when integrity is set
              let opaqueRedirectRejected = false;
              try {
                await fetch("/redir", { redirect: "manual", integrity: "\#(sha256)" });
              } catch (e) {
                opaqueRedirectRejected = e instanceof TypeError;
              }

              // data: and blob: URLs enforce SRI too
              const dataOk = await fetch("data:text/plain,verified-body", { integrity: "\#(sha256)" });
              const dataOkText = await dataOk.text();
              let dataBadRejected = false;
              try {
                await fetch("data:text/plain,verified-body", { integrity: "\#(badSha256)" });
              } catch (e) {
                dataBadRejected = e instanceof TypeError;
              }
              const blobURL = URL.createObjectURL(new Blob(["verified-body"], { type: "text/plain" }));
              const blobOk = await fetch(blobURL, { integrity: "\#(sha256)" });
              const blobOkText = await blobOk.text();
              let blobBadRejected = false;
              try {
                await fetch(blobURL, { integrity: "\#(badSha256)" });
              } catch (e) {
                blobBadRejected = e instanceof TypeError;
              }
              URL.revokeObjectURL(blobURL);

              const checks = [
                ok256.status === 200 && ok256Text === "verified-body",
                ok384.status === 200 && streamed === "verified-body",
                mismatchRejected,
                strongestRejected,
                unknownAlg.status === 200 && unknownText === "verified-body",
                opaqueRejected,
                opaqueRedirectRejected,
                dataOkText === "verified-body",
                dataBadRejected,
                blobOkText === "verified-body",
                blobBadRejected,
              ];
              document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            })();
            """#,
            session: session
        )
        #expect(result == "passed")
    }

    @Test func fetchKeepaliveEnforcesShared64KiBQuotaAndReleasesOnSettlementAndAbort() async throws {
        let session = FetchFeatureTransport.session()
        let result = try await runScript(
            #"""
            (async () => {
              const over = new Uint8Array(65537);
              const exact = new Uint8Array(65536);
              const halfPlus = new Uint8Array(40000);
              const secondChunk = new Uint8Array(30000);

              // 1. Single body > 64 KiB rejects with TypeError
              let overRejected = false;
              try {
                await fetch("/echo", { method: "POST", body: over, keepalive: true });
              } catch (e) {
                overRejected = e instanceof TypeError;
              }

              // 2. Exact 64 KiB succeeds and releases quota on settlement
              const r1 = await fetch("/echo", { method: "POST", body: exact, keepalive: true });
              const r2 = await fetch("/echo", { method: "POST", body: exact, keepalive: true });

              // 3. Concurrent in-flight keepalive fetches share the 64 KiB quota (40k + 30k > 64k)
              //    and share quota with navigator.sendBeacon; abort releases quota immediately.
              const ac = new AbortController();
              const inflight = fetch("/echo", {
                method: "POST",
                body: halfPlus,
                keepalive: true,
                signal: ac.signal,
              });
              let concurrentRejected = false;
              try {
                await fetch("/echo", { method: "POST", body: secondChunk, keepalive: true });
              } catch (e) {
                concurrentRejected = e instanceof TypeError;
              }
              const beaconRejectedWhileFull = !navigator.sendBeacon("/echo", secondChunk);

              // Abort frees quota immediately so another 64 KiB keepalive succeeds
              ac.abort("cancelled");
              let abortRejected = false;
              try { await inflight; } catch (e) { abortRejected = e === "cancelled"; }

              const afterAbort = await fetch("/echo", { method: "POST", body: exact, keepalive: true });

              const checks = [
                overRejected,
                r1.status === 200,
                r2.status === 200,
                concurrentRejected,
                beaconRejectedWhileFull,
                abortRejected,
                afterAbort.status === 200,
              ];
              document.title = checks.every(Boolean) ? "passed" : checks.map((v, i) => v ? "" : i).filter(Boolean).join(",");
            })();
            """#,
            session: session
        )
        #expect(result == "passed")
    }

    @Test func browserSessionFetchRedirectModesWorkDirectly() async throws {
        let session = FetchFeatureTransport.session()
        let redirURL = URL(string: "https://fetch.example.test/redir")!

        let followed = try await session.fetch(redirURL, redirectMode: .follow)
        #expect(followed.status == 200)
        #expect(followed.redirected == true)
        #expect(followed.isOpaqueRedirect == false)
        #expect(String(decoding: followed.data, as: UTF8.self) == "final-payload")

        let manual = try await session.fetch(redirURL, redirectMode: .manual)
        #expect(manual.isOpaqueRedirect == true)
        #expect(manual.redirected == false)
        #expect(manual.headers.isEmpty)
        #expect(manual.data.isEmpty)

        await #expect(throws: BrowserSessionError.redirectDisallowed) {
            _ = try await session.fetch(redirURL, redirectMode: .error)
        }
    }
}

private final class FetchFeatureTransport: URLProtocol, @unchecked Sendable {
    static func session() -> BrowserSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FetchFeatureTransport.self]
        return BrowserSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var status = 200
        var headers: [String: String] = ["Content-Type": "text/plain"]
        var body = Data()

        switch url.path {
        case "/redir":
            status = 302
            headers["Location"] = "/final"
            headers["X-Secret"] = "hidden"
            body = Data("redirect-body".utf8)
        case "/redir-noloc":
            status = 302
            body = Data("no-location".utf8)
        case "/final":
            status = 200
            body = Data("final-payload".utf8)
        case "/sri":
            status = 200
            body = Data("verified-body".utf8)
        case "/echo":
            status = 200
            body = Data("ok".utf8)
        default:
            status = 404
        }

        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
