import Foundation
import Networking
import Testing

@testable import Web

@Suite("WebRTC peer connection transport")
struct ScriptRTCPeerConnectionConnectivityTests {
    /// The page counts its steps in the title, and each step gets the whole wait limit. The exchange
    /// takes dozens of page tasks, which a busy Mac can hold back for seconds each, so a limit on all
    /// of it, or on the test, would also fail a connection that still advances.
    @Test func exchangedHostCandidatesConnectTwoDocumentPeerConnections() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  let steps = 0;
                  let finished = false;
                  const advance = () => {
                    if (!finished) document.title = `pending ${steps += 1}`;
                  };
                  advance();
                  const first = new RTCPeerConnection();
                  const second = new RTCPeerConnection();
                  let forwarded = 0;
                  let failed = 0;
                  const forward = destination => event => {
                    advance();
                    const candidate = event.candidate;
                    if (candidate) forwarded += 1;
                    destination.addIceCandidate(candidate).catch(() => { failed += 1; });
                  };
                  const complete = () => {
                    advance();
                    if (
                      first.connectionState !== "connected" ||
                      second.connectionState !== "connected" ||
                      first.sctp.state !== "connected" ||
                      second.sctp.state !== "connected"
                    ) return;
                    finished = true;
                    document.title = [
                      first.connectionState,
                      second.connectionState,
                      first.sctp.state,
                      second.sctp.state,
                      forwarded,
                      failed
                    ].join("|");
                    first.close();
                    second.close();
                  };
                  first.onicecandidate = forward(second);
                  second.onicecandidate = forward(first);
                  first.onconnectionstatechange = complete;
                  second.onconnectionstatechange = complete;
                  first.createDataChannel("probe");
                  const offer = await first.createOffer();
                  advance();
                  await first.setLocalDescription(offer);
                  advance();
                  await second.setRemoteDescription(offer);
                  advance();
                  const answer = await second.createAnswer();
                  advance();
                  await second.setLocalDescription(answer);
                  advance();
                  await first.setRemoteDescription(answer);
                  advance();
                  first.sctp.addEventListener("statechange", complete);
                  second.sctp.addEventListener("statechange", complete);
                  complete();
                })().catch(error => {
                  finished = true;
                  document.title = ["error", error.name, error.message].join("|");
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }

        try await page.prepare(session: session)
        var step = ""
        while page.title.hasPrefix("pending"), page.title != step {
            step = page.title
            try await waitForResult(on: page, session: session) { $0.title != step }
        }

        let state = page.title.split(separator: "|", omittingEmptySubsequences: false)
        guard state.count == 6 else {
            Issue.record("Expected peer state summary, received '\(page.title)' with \(page.diagnostics)")
            return
        }
        #expect(state[0] == "connected")
        #expect(state[1] == "connected")
        #expect(state[2] == "connected")
        #expect(state[3] == "connected")
        #expect(Int(state[4]) ?? 0 > 0)
        #expect(state[5] == "0")
        #expect(page.diagnostics.isEmpty)
    }
}
