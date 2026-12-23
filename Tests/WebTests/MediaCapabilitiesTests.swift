import Foundation
import Networking
import Testing

@testable import Web

@Suite struct MediaCapabilitiesTests {
    private static let video = "width: 640, height: 360, bitrate: 1e6, framerate: 30"

    @Test func answersAgreeWithThePlayers() async throws {
        let page = Page(
            html: """
                <script>
                (async () => {
                  const video = { \(Self.video) };
                  const player = document.createElement('video');
                  const differences = [];
                  const types = ['video/mp4; codecs="avc1.42E01E"', 'video/mp4; codecs="hvc1.1.6.L93.B0"',
                    'video/mp4; codecs="unknown"', 'video/webm; codecs="vp09.00.10.08"', 'video/quicktime',
                    'audio/mp4; codecs="mp4a.40.2"', 'audio/mpeg', 'audio/unknown', 'audio/wav'];
                  for (const contentType of types) {
                    const kind = contentType.slice(0, 5);
                    const configuration = kind === 'video' ? { ...video, contentType } : { contentType };
                    for (const [type, expected] of [['file', player.canPlayType(contentType) !== ''],
                                                    ['media-source', MediaSource.isTypeSupported(contentType)]]) {
                      const info = await navigator.mediaCapabilities.decodingInfo({ type, [kind]: configuration });
                      if (info.supported !== expected || !expected && (info.smooth || info.powerEfficient))
                        differences.push(type + ' ' + contentType);
                    }
                  }
                  const check = async (contentType, options = {}, type = 'file', method = 'decodingInfo') =>
                    (await navigator.mediaCapabilities[method]({ type, video: { ...video, contentType, ...options } }));
                  const h264 = 'video/mp4; codecs="avc1.42E01E"';
                  const small = await check(h264);
                  const huge = await check(h264, { width: 16384, height: 16384, framerate: 240 });
                  const wide = await check(h264, { transferFunction: 'pq', hdrMetadataType: 'smpteSt2086' });
                  const encodes = async (contentType, type) =>
                    (await check(contentType, {}, type, 'encodingInfo')).supported;
                  document.title = [differences.join(), small.supported, small.smooth, small.keySystemAccess,
                    JSON.stringify(small.configuration), huge.supported, huge.smooth, wide.supported,
                    await encodes('video/VP8', 'webrtc'), await encodes('video/H264;packetization-mode=1', 'webrtc'),
                    await encodes('video/H264;packetization-mode=0', 'webrtc'), await encodes('video/AV1', 'webrtc'),
                    await encodes(h264, 'record')].join('|');
                })().catch(error => { document.title = String(error); });
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let configuration =
            #"{"type":"file","video":{"contentType":"video/mp4; codecs=\"avc1.42E01E\"","width":640,"#
            + #""height":360,"bitrate":1000000,"framerate":30}}"#
        #expect(
            page.title == "|true|true||\(configuration)|true|false|false|true|true|false|false|false"
        )
    }

    @Test func workersShareTheAPIAndInvalidConfigurationsReject() async throws {
        let worker = DedicatedWorkerRuntime(isSecureContext: true)
        defer { worker.terminate() }
        _ = await worker.run(
            """
            var results = [];
            const video = { contentType: 'video/mp4; codecs="avc1.42E01E"', \(Self.video) };
            const audio = { contentType: 'audio/mpeg' };
            const { decodingInfo } = MediaCapabilities.prototype;
            const calls = [
              [{ type: 'file', audio, video }], [{ type: 'file', audio, keySystemConfiguration: {} }],
              [], [{ type: 'file' }], [{ audio }], [{ type: 'other', audio }],
              [{ type: 'file', audio: { contentType: 'video/mp4' } }], [{ type: 'file', audio: {} }],
              [{ type: 'file', video: { ...video, framerate: 0 } }],
              [{ type: 'file', video: { ...video, width: undefined } }],
              [{ type: 'file', video: { ...video, contentType: 'video/mp4; codecs="avc1.42E01E, mp4a.40.2"' } }],
              [{ type: 'file', video: { ...video, contentType: 'video/mp4; profile=1' } }],
            ];
            for (const receiver of [navigator.mediaCapabilities, {}])
              for (const call of receiver === navigator.mediaCapabilities ? calls : calls.slice(0, 1))
                decodingInfo.apply(receiver, call)
                  .then(info => results.push(info.supported), error => results.push(error.name));
            """
        )
        let rejections = Array(repeating: "TypeError", count: 11).joined(separator: ",")
        #expect(await worker.run("results.join()") == .value("true,false," + rejections))
    }
}
