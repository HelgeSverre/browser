import Foundation
import Networking
import Testing

@testable import Web

@Suite("WebRTC value and event interfaces")
struct ScriptWebRTCTests {
    @Test func sessionDescriptionValidatesTypeAndSerializes() async throws {
        let page = Page(
            html: """
                <script>
                const offer = new RTCSessionDescription({ type: "offer", sdp: "v=0\\r\\n" });
                const coerced = new RTCSessionDescription({ type: { toString() { return "answer"; } } });
                const json = offer.toJSON();
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  RTCSessionDescription.length,
                  offer.type,
                  offer.sdp === "v=0\\r\\n",
                  coerced.type,
                  coerced.sdp === "",
                  json.type === "offer" && json.sdp === "v=0\\r\\n",
                  throwsTypeError(() => new RTCSessionDescription()),
                  throwsTypeError(() => new RTCSessionDescription({})),
                  throwsTypeError(() => new RTCSessionDescription({ type: "invalid" }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "1,offer,true,answer,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func iceCandidateParsesGrammarValidatesKeysAndRejectsMalformedStrings() async throws {
        let page = Page(
            html: """
                <script>
                const udp = new RTCIceCandidate({
                  candidate: "candidate:1905690388 1 UDP 2113937151 2001:db8::1 58041 typ HOST generation 0",
                  sdpMid: "audio",
                  usernameFragment: "ufrag1",
                  relayProtocol: "udp",
                  url: "stun:stun.example.test"
                });
                const tcp = new RTCIceCandidate({
                  candidate: "candidate:435653019 2 TCP 1845501695 192.0.2.10 4444 typ srflx raddr 198.51.100.1 rport 22222 tcptype ACTIVE",
                  sdpMLineIndex: 1
                });
                const bad = new RTCIceCandidate({
                  candidate: "candidate:1 1 tcp 100 192.0.2.10 4444 typ host",
                  sdpMid: "data"
                });
                const cloned = new RTCIceCandidate(udp);
                const signaled = new RTCIceCandidate(JSON.parse(JSON.stringify(udp)));
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  udp.foundation, udp.component, udp.protocol, udp.priority, udp.address, udp.port, udp.type,
                  tcp.component, tcp.protocol, tcp.type, tcp.relatedAddress, tcp.relatedPort, tcp.tcpType,
                  bad.foundation === null && bad.address === null && bad.candidate.startsWith("candidate:"),
                  cloned.relayProtocol === "udp" && cloned.url === "stun:stun.example.test",
                  signaled.relayProtocol === null && signaled.url === null,
                  throwsTypeError(() => new RTCIceCandidate()),
                  throwsTypeError(() => new RTCIceCandidate({ candidate: "candidate:1 1 udp 100 192.0.2.1 5000 typ host" }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == "1905690388,rtp,udp,2113937151,2001:db8::1,58041,host,"
                + "rtcp,tcp,srflx,198.51.100.1,22222,active,true,true,true,true,true"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func iceEventValidatesCandidateAndInheritsEvent() async throws {
        let page = Page(
            html: """
                <script>
                const candidate = new RTCIceCandidate({ sdpMid: "0" });
                const event = new RTCPeerConnectionIceEvent("icecandidate", {
                  candidate,
                  url: "stun:example.test",
                  bubbles: true,
                  cancelable: true
                });
                const empty = new RTCPeerConnectionIceEvent("icecandidate");
                const throwsTypeError = fn => {
                  try { fn(); return false; } catch (error) { return error instanceof TypeError; }
                };
                document.title = [
                  event instanceof Event,
                  event.candidate === candidate,
                  event.url,
                  event.bubbles,
                  event.cancelable,
                  empty.candidate === null,
                  empty.url === null,
                  throwsTypeError(() => new RTCPeerConnectionIceEvent()),
                  throwsTypeError(() => new RTCPeerConnectionIceEvent("icecandidate", { candidate: { sdpMid: "0" } }))
                ].join(",");
                </script>
                """,
            url: URL(string: "https://embedder.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,stun:example.test,true,true,true,true,true,true")
        #expect(page.diagnostics.isEmpty)
    }
}
