import Foundation
import Networking
import Testing
import WebRTC

@testable import Web

@Suite("WebRTC video frame statistics")
struct ScriptRTCVideoStatisticsTests {
    @Test func videoCountersFollowPicturesAndSynchronizationSources() throws {
        let transceiver = ScriptRTCRtpTransceiver(
            kind: "video",
            sender: ScriptRTCRtpSender(kind: "video", trackObject: nil, streamObjects: []),
            receiver: ScriptRTCRtpReceiver(kind: "video", trackObject: nil),
            localSSRC: 9
        )
        transceiver.configureVideoStatistics(sending: true, remoteSSRC: 42)
        let local = try #require(transceiver.outboundVideo)
        let remote = try #require(transceiver.inboundVideo)
        #expect(remote.snapshot().framesReceived == nil)
        let timestamp = try RTCMediaTime(value: 1, timescale: 90_000)
        let parameters = Data([0x67, 1])
        remote.receiveUnit(isVP8: false)
        try remote.receivePicture(
            RTCH264AccessUnit(
                timestamp: timestamp,
                isKeyFrame: false,
                nalUnits: [parameters]
            )
        )
        #expect(remote.snapshot().framesReceived == 0)
        // Two slices of the same picture are one frame, independent of decoding.
        let slices = [Data([0x65, 2]), Data([0x65, 3])]
        for _ in slices { remote.receiveUnit(isVP8: false) }
        try remote.receivePicture(
            RTCH264AccessUnit(
                timestamp: timestamp,
                isKeyFrame: true,
                nalUnits: slices,
                parameterSets: [parameters]
            )
        )
        let beforeDecode = remote.snapshot()
        #expect(beforeDecode.framesReceived == 1)
        #expect(beforeDecode.framesDecoded == 0)
        remote.decoded()
        remote.receiveUnit(isVP8: true)
        local.encoded()
        transceiver.configureVideoStatistics(sending: false, remoteSSRC: nil)
        transceiver.configureVideoStatistics(sending: true, remoteSSRC: 42)
        #expect(transceiver.inboundVideo?.id == remote.id)
        #expect(transceiver.inboundVideo?.snapshot().framesReceived == 2)
        #expect(transceiver.inboundVideo?.snapshot().framesDecoded == 1)
        transceiver.configureVideoStatistics(sending: true, remoteSSRC: 81)
        #expect(transceiver.inboundVideo?.snapshot().framesReceived == nil)
        transceiver.configureVideoStatistics(sending: true, remoteSSRC: 42)
        #expect(transceiver.inboundVideo?.id != remote.id)
        #expect(transceiver.outboundVideo?.id == local.id)
        #expect(transceiver.outboundVideo?.snapshot().framesEncoded == 1)
    }

    @Test func negotiatedVideoSenderReportsZeroBeforeItsFirstFrame() async throws {
        let page = Page(
            html: """
                <canvas></canvas><script>
                (async () => {
                  const a = new RTCPeerConnection(), b = new RTCPeerConnection();
                  const video = document.querySelector('canvas').captureStream(0).getVideoTracks()[0];
                  const tx = a.addTransceiver(video, { direction: 'sendonly' });
                  const offer = await a.createOffer();
                  await a.setLocalDescription(offer);
                  await b.setRemoteDescription(offer);
                  await b.setLocalDescription(await b.createAnswer());
                  await a.setRemoteDescription(b.localDescription);
                  const report = await a.getStats();
                  const sent = [...report.values()].find(s => s.type === 'outbound-rtp');
                  const incoming = [...(await b.getStats()).values()].some(s => s.type === 'inbound-rtp');
                  document.title = [sent?.kind, sent?.mid === tx.mid, typeof sent?.ssrc,
                    sent?.framesEncoded, sent?.framesSent, sent && (await a.getStats()).has(sent.id), incoming].join(',');
                  video.stop();
                  a.close();
                  b.close();
                })().catch(e => document.title = String(e));
                </script>
                """,
            url: URL(string: "https://rtp.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "video,true,number,0,0,true,false")
        #expect(page.diagnostics.isEmpty)
    }
}
