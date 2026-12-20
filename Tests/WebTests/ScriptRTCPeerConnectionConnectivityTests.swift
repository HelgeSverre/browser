import Foundation
import Networking
import Testing

@testable import Web

@Suite("WebRTC peer connection transport")
struct ScriptRTCPeerConnectionConnectivityTests {
    @Test(.timeLimit(.minutes(1)))
    func exchangedHostCandidatesConnectTwoDocumentPeerConnections() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                (async () => {
                  document.title = "pending";
                  const first = new RTCPeerConnection();
                  const second = new RTCPeerConnection();
                  let forwarded = 0;
                  let failed = 0;
                  const forward = destination => event => {
                    const candidate = event.candidate;
                    if (candidate) forwarded += 1;
                    destination.addIceCandidate(candidate).catch(() => { failed += 1; });
                  };
                  const complete = () => {
                    if (
                      first.connectionState !== "connected" ||
                      second.connectionState !== "connected" ||
                      first.sctp.state !== "connected" ||
                      second.sctp.state !== "connected"
                    ) return;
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
                  await first.setLocalDescription(offer);
                  await second.setRemoteDescription(offer);
                  const answer = await second.createAnswer();
                  await second.setLocalDescription(answer);
                  await first.setRemoteDescription(answer);
                  first.sctp.addEventListener("statechange", complete);
                  second.sctp.addEventListener("statechange", complete);
                  complete();
                })().catch(error => {
                  document.title = ["error", error.name, error.message].join("|");
                });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }

        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session)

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

    private func waitForResult(on page: Page, session: BrowserSession) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        var iterator = signals.makeAsyncIterator()

        while page.title == "pending", ContinuousClock.now < deadline {
            let (nextDeadline, _) = page.observeTasks(wake)
            if let nextDeadline, nextDeadline <= .now {
                _ = try await page.runDueTask(session: session)
                continue
            }
            let target = min(nextDeadline ?? deadline, deadline)
            let alarm = Task {
                try? await Task.sleep(until: target, clock: .continuous)
                wake.yield()
            }
            _ = await iterator.next()
            alarm.cancel()
        }
    }
}
