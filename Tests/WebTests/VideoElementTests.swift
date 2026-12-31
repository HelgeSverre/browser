import Foundation
import Graphics
import HTML
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

private final class StubAudioOutput: AudioOutput, @unchecked Sendable {
    var muted = false
    private(set) var playing = false
    private let onPlay: () -> Void
    private let finish: @Sendable (Bool) -> Void

    init(data: Data, onPlay: @escaping () -> Void, finish: @escaping @Sendable (Bool) -> Void) {
        self.onPlay = onPlay
        self.finish = finish
        _ = data
    }

    let duration = Double.nan
    let currentTime = 0.0
    func setMuted(_ muted: Bool) { self.muted = muted }
    func setVolume(_ volume: Double) {}
    func setPlaybackRate(_ rate: Double) {}
    func seek(to time: Double, completed: @escaping @Sendable () -> Void) { completed() }
    func play(started: @escaping @Sendable (Bool) -> Void) {
        playing = true
        onPlay()
        started(true)
    }

    func pause() { playing = false }
    func stop() { playing = false }
    func setOutputDevice(_ routingID: String?) throws {}
    func complete() { finish(true) }
}

@Suite struct VideoElementTests {
    @Test func sourceSelectionKeepsAnExplicitEmptySourceAndSkipsUnsupportedCandidates() throws {
        let document = HTMLParser.parse(
            """
            <video src=""><source src="usable.mp4" type="video/mp4">
            <source src="skip.bin" type="application/octet-stream"><source src="playlist.m3u8"></video>
            """
        )
        let node = try #require(document.descendants.first { $0.tag == "video" })
        let element = VideoElement(node)
        let base = URL(string: "https://example.test/path/")!

        #expect(element.sources(relativeTo: base).isEmpty)
        let firstKey = element.sourceKey
        node.removeAttribute("src")
        #expect(
            element.sources(relativeTo: base).map(\.absoluteString) == [
                "https://example.test/path/usable.mp4"
            ]
        )
        #expect(element.sourceKey != firstKey)
    }

    @Test func nativeMediaSupportRejectsManifestAndUnknownTypes() {
        #expect(VideoElement.canPlayType("application/vnd.apple.mpegurl") == "")
        #expect(VideoElement.canPlayType("application/octet-stream") == "")
        #expect(["maybe", "probably"].contains(VideoElement.canPlayType("video/mp4")))
    }

    @Test func videoInheritsMediaMembersAndReflectsVideoAttributes() async throws {
        let page = Page(
            html: """
                <video></video>
                <script>
                const video = document.querySelector("video");
                const inherited = video instanceof HTMLVideoElement &&
                  video instanceof HTMLMediaElement &&
                  typeof HTMLMediaElement.prototype.play === "function" &&
                  typeof HTMLMediaElement.prototype.pause === "function" &&
                  typeof HTMLMediaElement.prototype.canPlayType === "function" &&
                  video.NETWORK_EMPTY === 0 && video.HAVE_ENOUGH_DATA === 4;
                video.width = 640; video.height = 360;
                video.playsInline = true; video.muted = true; video.volume = 0.25;
                const playable = ["maybe", "probably"].includes(video.canPlayType("video/mp4"));
                const audioType = HTMLMediaElement.prototype.canPlayType.call(
                  document.createElement("audio"), "audio/mp4");
                const audio = document.createElement("audio");
                let audioMediaMembers = true;
                try {
                  void audio.readyState; void audio.networkState; void audio.seeking;
                  void audio.duration; void audio.buffered.length; void audio.currentSrc;
                  audio.preload = "metadata"; audio.controls = true; audio.autoplay = true;
                  audio.defaultMuted = true; audio.volume = 0.5; audio.playbackRate = 0;
                  audio.currentTime = 0; HTMLMediaElement.prototype.load.call(audio);
                  HTMLMediaElement.prototype.pause.call(audio);
                } catch (error) { audioMediaMembers = false; }
                video.poster = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";
                let handlerRan = false;
                video.onplay = () => handlerRan = true;
                video.dispatchEvent(new Event("play"));
                let rejected = false;
                let unsupportedRate = false, invalidTime = false;
                try { video.volume = 2; } catch (error) { rejected = error.name === "IndexSizeError"; }
                try { video.playbackRate = -1; } catch (error) { unsupportedRate = error.name === "NotSupportedError"; }
                try { video.currentTime = NaN; } catch (error) { invalidTime = error.name === "TypeError"; }
                video.playbackRate = 0;
                if (inherited && playable && video.error === null &&
                    video.width === 640 && video.height === 360 &&
                    video.videoWidth === 0 && video.videoHeight === 0 &&
                    video.poster.startsWith("data:image/gif") && typeof audioType === "string" &&
                    video.playsInline && video.muted && video.volume === 0.25 && video.playbackRate === 0 &&
                    handlerRan && rejected && unsupportedRate && invalidTime && audioMediaMembers)
                  document.title = "media-video";
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "media-video")
    }

    @Test func audioConstructorPlaysSoundAndSetsMediaErrorOnFailure() async throws {
        let played = Mutex(0)
        let session = BrowserSession()
        let vttAudioData = Data("RIFF".utf8).base64EncodedString()
        let page = Page(
            html: """
                <script>
                  const a = new Audio("data:audio/wav;base64,\(vttAudioData)");
                  const checks = [
                    Audio.prototype === HTMLAudioElement.prototype,
                    a instanceof HTMLAudioElement,
                    a instanceof HTMLMediaElement,
                    a.preload === "auto",
                    a.src.startsWith("data:audio/wav;base64,"),
                    MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED === 4,
                    MediaError.prototype.MEDIA_ERR_ABORTED === 1,
                    Object.prototype.hasOwnProperty.call(TimeRanges.prototype, "length"),
                    Object.prototype.hasOwnProperty.call(TimeRanges.prototype, "start"),
                    Object.prototype.hasOwnProperty.call(TimeRanges.prototype, "end"),
                  ];
                  let badConstruct = 0;
                  for (const fn of [() => new MediaError(), () => new TimeRanges()]) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) badConstruct++; }
                  }
                  checks.push(badConstruct === 2);
                  let rangeErr = "";
                  try { a.buffered.start(0); } catch (e) { rangeErr = e.name; }
                  checks.push(rangeErr === "IndexSizeError");
                  window.__audio = a;
                  window.__checks = checks;
                  window.__log = [];
                  a.addEventListener("playing", () => window.__log.push("playing"));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.audio.activated = true
        page.audio.makeOutput = { data, finish in
            StubAudioOutput(data: data, onPlay: { played.withLock { $0 += 1 } }, finish: finish)
        }
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            "window.__audio.play().then(() => window.__log.push('resolved'));",
            in: page.console,
            session: session
        )
        for _ in 0..<20 {
            if page.isPlayingAudio { break }
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try await page.evaluateConsole(
            "document.title = window.__checks.every(Boolean) + '|' + window.__log.join(',');",
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(played.withLock { $0 } == 1)
        #expect(page.title == "true|playing,resolved")

        // Verify failure populates a real MediaError instance.
        page.audio.makeOutput = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        _ = try await page.evaluateConsole(
            """
            const bad = new Audio("data:audio/wav;base64,\(vttAudioData)");
            bad.play().catch(e => {
              document.title = (bad.error instanceof MediaError) + '|' + bad.error.code + '|' + e.name;
            });
            """,
            in: page.console,
            session: session
        )
        for _ in 0..<20 {
            _ = try await page.runDueTask(session: session)
            if page.title.hasPrefix("true|4|") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.title == "true|4|NotSupportedError")
    }

    @Test func webVTTParserHandlesHeaderNotesTimestampsAndSettings() {
        let vtt = """
            \u{FEFF}WEBVTT - Sample

            NOTE comment block
            ignored line

            STYLE
            ::cue { color: white; }

            intro
            00:00.500 --> 00:02.000 align:start line:10% size:80%
            Hello world
            Second line

            00:01:05.250 --> 00:01:08.000
            Later line
            """
        let cues = WebVTTParser.parse(vtt)
        #expect(cues.count == 2)
        #expect(cues[0].id == "intro")
        #expect(cues[0].startTime == 0.5)
        #expect(cues[0].endTime == 2.0)
        #expect(cues[0].text == "Hello world\nSecond line")
        #expect(cues[0].align == "start")
        #expect(cues[0].line == 10)
        #expect(!cues[0].snapToLines)
        #expect(cues[0].size == 80)
        #expect(cues[1].startTime == 65.25)
        #expect(cues[1].endTime == 68.0)
        #expect(cues[1].text == "Later line")
    }

    @Test func textTracksVTTCueAndWebVTTCaptionsShowAtCueTimes() async throws {
        let vtt = """
            WEBVTT

            c1
            00:00.000 --> 00:02.000
            First caption

            c2
            00:02.000 --> 00:04.000
            Second caption
            """
        let encoded = Data(vtt.utf8).base64EncodedString()
        let session = BrowserSession()
        let page = Page(
            html: """
                <video id="v" width="320" height="180">
                  <track id="t" kind="captions" srclang="en" label="English" default src="data:text/vtt;base64,\(encoded)">
                </video>
                <script>
                  const v = document.getElementById("v");
                  const tEl = document.getElementById("t");
                  const checks = [
                    Object.getPrototypeOf(VTTCue.prototype) === TextTrackCue.prototype,
                    Object.getPrototypeOf(TextTrackCue.prototype) === EventTarget.prototype,
                    Object.getPrototypeOf(TextTrack.prototype) === EventTarget.prototype,
                    Object.getPrototypeOf(TextTrackList.prototype) === EventTarget.prototype,
                    HTMLTrackElement.LOADED === 2,
                    v.textTracks instanceof TextTrackList,
                    v.textTracks.length === 1,
                    tEl.track === v.textTracks[0],
                    tEl.track.mode === "showing",
                    Object.prototype.hasOwnProperty.call(HTMLMediaElement.prototype, "textTracks"),
                    Object.prototype.hasOwnProperty.call(HTMLMediaElement.prototype, "addTextTrack"),
                  ];
                  const added = v.addTextTrack("metadata", "Meta", "en");
                  const manualCue = new VTTCue(1, 3, "Manual");
                  manualCue.id = "m1";
                  added.addCue(manualCue);
                  checks.push(
                    v.textTracks.length === 2 &&
                    added.cues.length === 1 &&
                    added.cues.getCueById("m1") === manualCue &&
                    manualCue.getCueAsHTML() instanceof DocumentFragment &&
                    manualCue.getCueAsHTML().textContent === "Manual"
                  );
                  added.mode = "disabled";
                  checks.push(added.cues === null && added.activeCues === null);
                  window.__captionEvents = [];
                  tEl.track.oncuechange = () => window.__captionEvents.push("cue:" + tEl.track.activeCues.length);
                  tEl.addEventListener("load", () => {
                    window.__captionEvents.push("loaded:" + tEl.track.cues.length);
                    document.title = checks.every(Boolean) + "|" + window.__captionEvents.join(",");
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        for _ in 0..<20 {
            if page.title.hasPrefix("true|") { break }
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title.hasPrefix("true|"))
        #expect(page.title.contains("loaded:2"))

        // At t = 0, "First caption" is active and painted inside the video box.
        let layout0 = page.makeLayout(viewport: CGSize(width: 400, height: 300))
        let texts0 = layout0.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            guard case .text(let s, _, _, _, _) = command else { return nil }
            return s
        }
        #expect(texts0.contains("First caption"))
        #expect(!texts0.contains("Second caption"))

        // Advancing time to 2.5s swaps the active cue and painted caption to "Second caption".
        try await {
            guard let scripts = page.scripts,
                let videoNode = page.document.descendants.first(where: { $0.tag == "video" })
            else { return }
            try scripts.textTracks.updateActiveCues(for: videoNode, currentTime: 2.5, in: scripts)
        }()
        let layout1 = page.makeLayout(viewport: CGSize(width: 400, height: 300))
        let texts1 = layout1.paint(scroll: 0).displayList.commands.compactMap { command -> String? in
            guard case .text(let s, _, _, _, _) = command else { return nil }
            return s
        }
        #expect(!texts1.contains("First caption"))
        #expect(texts1.contains("Second caption"))
    }

    @Test func videoPlaybackQualityFrameCallbackAndPictureInPicture() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <video id="v" width="320" height="180"></video>
                <script>
                  const v = document.getElementById("v");
                  const checks = [
                    Object.prototype.hasOwnProperty.call(HTMLVideoElement.prototype, "getVideoPlaybackQuality"),
                    Object.prototype.hasOwnProperty.call(HTMLVideoElement.prototype, "requestVideoFrameCallback"),
                    Object.prototype.hasOwnProperty.call(HTMLVideoElement.prototype, "cancelVideoFrameCallback"),
                    Object.prototype.hasOwnProperty.call(HTMLVideoElement.prototype, "requestPictureInPicture"),
                    Object.prototype.hasOwnProperty.call(HTMLVideoElement.prototype, "disablePictureInPicture"),
                    Object.prototype.hasOwnProperty.call(Document.prototype, "pictureInPictureEnabled"),
                    Object.prototype.hasOwnProperty.call(Document.prototype, "pictureInPictureElement"),
                    Object.prototype.hasOwnProperty.call(Document.prototype, "exitPictureInPicture"),
                    Object.getPrototypeOf(PictureInPictureWindow.prototype) === EventTarget.prototype,
                    Object.getPrototypeOf(PictureInPictureEvent.prototype) === Event.prototype,
                  ];

                  const q0 = v.getVideoPlaybackQuality();
                  checks.push(q0 instanceof VideoPlaybackQuality && q0.totalVideoFrames === 0 && q0.droppedVideoFrames === 0 && q0.corruptedVideoFrames === 0);

                  let badCb = false;
                  try { v.requestVideoFrameCallback("nope"); } catch (e) { badCb = e instanceof TypeError; }
                  checks.push(badCb);

                  const canceledHandle = v.requestVideoFrameCallback(() => { window.__canceledRan = true; });
                  v.cancelVideoFrameCallback(canceledHandle);
                  const liveHandle = v.requestVideoFrameCallback((now, meta) => {
                    window.__frameMeta = meta;
                  });
                  checks.push(liveHandle > canceledHandle && canceledHandle >= 1);

                  window.__pipLog = [];
                  v.onenterpictureinpicture = e => window.__pipLog.push("enter:" + (e instanceof PictureInPictureEvent) + ":" + e.pictureInPictureWindow.width);
                  v.onleavepictureinpicture = e => window.__pipLog.push("leave:" + (e instanceof PictureInPictureEvent));

                  Promise.all([
                    v.requestPictureInPicture().catch(e => window.__pipLog.push("unready:" + e.name)),
                    document.exitPictureInPicture().catch(e => window.__pipLog.push("exitEmpty:" + e.name)),
                  ]).then(() => {
                    document.title = checks.every(Boolean) + "|" + window.__pipLog.join(",");
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|unready:InvalidStateError,exitEmpty:InvalidStateError")

        // Simulate metadata ready + a presented video frame, then test rVFC and PiP enter/exit.
        if let scripts = page.scripts,
            let videoNode = page.document.descendants.first(where: { $0.tag == "video" })
        {
            let el = scripts.video.element(for: videoNode)
            el.readyState = 4
            el.naturalSize = CGSize(width: 640, height: 360)
            el.totalVideoFrames = 1
            scripts.videoFrames.notifyFrame(
                for: videoNode,
                mediaTime: 0.5,
                width: 640,
                height: 360,
                presentedFrames: 1,
                in: scripts
            )
        }
        _ = try await page.evaluateConsole(
            """
            (async () => {
              const v = document.getElementById("v");
              const q1 = v.getVideoPlaybackQuality();
              const win = await v.requestPictureInPicture();
              const active = document.pictureInPictureElement === v && win instanceof PictureInPictureWindow && win.width === 640 && win.height === 360;
              await document.exitPictureInPicture();
              const exited = document.pictureInPictureElement === null;
              v.disablePictureInPicture = true;
              let disabledErr = "";
              try { await v.requestPictureInPicture(); } catch (e) { disabledErr = e.name; }
              document.title = [
                q1.totalVideoFrames === 1,
                window.__canceledRan !== true,
                window.__frameMeta.presentedFrames === 1 && window.__frameMeta.mediaTime === 0.5 && window.__frameMeta.width === 640,
                active,
                exited,
                disabledErr === "InvalidStateError",
                window.__pipLog.includes("enter:true:640"),
                window.__pipLog.includes("leave:true"),
              ].join("|");
            })();
            """,
            in: page.console,
            session: session
        )
        try await page.settle(evaluating: [], for: .milliseconds(20), session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|true|true|true")
    }

    @Test func mediaPseudoClassesTrackVideoStateAndStyles() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  video { color: rgb(0, 0, 0); }
                  video:paused { color: rgb(1, 0, 0); }
                  video:playing { color: rgb(0, 1, 0); }
                  video:muted { background-color: rgb(2, 3, 4); }
                  video:seeking { outline-color: rgb(5, 6, 7); }
                  video:buffering { border-top-color: rgb(8, 9, 10); }
                  video:stalled { border-right-color: rgb(11, 12, 13); }
                  video:volume-locked { border-bottom-color: rgb(14, 15, 16); }
                </style>
                <video id="v"></video><div id="d"></div>
                <script>
                  const v = document.getElementById("v");
                  const d = document.getElementById("d");
                  const names = [":playing", ":paused", ":seeking", ":buffering", ":stalled", ":muted", ":volume-locked"];
                  const supported = names.every(p => CSS.supports("selector(" + p + ")"));
                  const divMatchesNone = names.every(p => !d.matches(p));
                  const initial = v.matches(":paused") && !v.matches(":playing") && !v.matches(":muted") &&
                    getComputedStyle(v).color === "rgb(1, 0, 0)";
                  v.muted = true;
                  const afterMute = v.matches(":muted") &&
                    getComputedStyle(v).backgroundColor === "rgb(2, 3, 4)";
                  v.muted = false;
                  v.setAttribute("muted", "");
                  const defaultAttrDoesNotOverrideLive = !v.matches(":muted");
                  document.title = [supported, divMatchesNone, initial, afterMute, defaultAttrDoesNotOverrideLive].join("|");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true")

        guard let scripts = page.scripts,
            let videoNode = page.document.descendants.first(where: { $0.tag == "video" })
        else {
            Issue.record("Missing video element")
            return
        }
        let el = scripts.video.element(for: videoNode)
        el.paused = false
        el.readyState = 2
        el.seeking = true
        el.stalled = true
        el.volumeLocked = true
        el.muted = true
        _ = try await page.evaluateConsole(
            """
            document.title = (() => {
              const v = document.getElementById("v");
              const s = getComputedStyle(v);
              return [
                v.matches(":playing"), !v.matches(":paused"), v.matches(":buffering"),
                v.matches(":seeking"), v.matches(":stalled"), v.matches(":muted"),
                v.matches(":volume-locked"),
                s.color === "rgb(0, 1, 0)",
                s.outlineColor === "rgb(5, 6, 7)",
                s.borderTopColor === "rgb(8, 9, 10)",
                s.borderRightColor === "rgb(11, 12, 13)",
                s.borderBottomColor === "rgb(14, 15, 16)",
              ].every(Boolean);
            })();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true")

        el.readyState = 4
        el.seeking = false
        el.stalled = false
        el.volumeLocked = false
        _ = try await page.evaluateConsole(
            """
            document.title = (() => {
              const v = document.getElementById("v");
              return v.matches(":playing") && !v.matches(":buffering") &&
                !v.matches(":seeking") && !v.matches(":stalled") && !v.matches(":volume-locked");
            })();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true")

        el.ended = true
        el.paused = true
        _ = try await page.evaluateConsole(
            "document.title = document.getElementById('v').matches(':paused') && !document.getElementById('v').matches(':playing');",
            in: page.console,
            session: session
        )
        #expect(page.title == "true")
    }

    @Test func cueTextParsingFollowsTheWebVTTTokenizerAndTreeRules() async throws {
        let cases: [(input: String, html: String)] = [
            (
                "a &amp; b &lt;&gt;&lrm;&rlm;&nbsp;&bogus; &amp",
                "a &amp; b &lt;&gt;\u{200E}\u{200F}&nbsp;&amp;bogus; &amp;amp"
            ),
            (
                "<c.x.y>1<b>2</b></c><v \n Ann   &amp; Lee >3</v><lang en-US>4</lang>",
                "<span class=\"x y\">1<b>2</b></span><span title=\"Ann &amp; Lee\">3</span><span lang=\"en-US\">4</span>"
            ),
            // Unterminated elements close at the end, `rt` needs a `ruby` parent and `</ruby>`
            // also closes an open `rt`.
            ("<rt>x</rt><i>y", "x<i>y</i>"),
            ("<ruby>a<rt>b</ruby>c", "<ruby>a<rt>b</rt></ruby>c"),
            // Unknown tags and unmatched end tags are dropped; after the first character of a
            // name, `/` and digits belong to the name.
            ("<u>a</b></q>b<q>c<h1>d<b/>e", "<u>abcde</u>"),
            ("<b>a<b/>c</b>d", "<b>ac</b>d"),
            ("<5:00.000>d", "d"),
            (
                "<00:01.500><1:02:03.004><001:02:03.004>",
                "<?timestamp 00:00:01.500?><?timestamp 01:02:03.004?><?timestamp 01:02:03.004?>"
            ),
        ]
        let page = Page(
            html: """
                <script>
                const cases = \(try String(decoding: JSONSerialization.data(withJSONObject: cases.map { [$0.input, $0.html] }), as: UTF8.self));
                const host = document.createElement("div");
                const failures = [];
                for (const [input, expected] of cases) {
                  host.replaceChildren(new VTTCue(0, 1, input).getCueAsHTML());
                  if (host.innerHTML !== expected) failures.push(input + " => " + host.innerHTML);
                }
                // Nesting depth is not limited.
                const depth = 10000;
                let node = new VTTCue(0, 1, "<b>".repeat(depth) + "x").getCueAsHTML();
                let levels = 0;
                while (node.firstChild && node.firstChild.nodeType === Node.ELEMENT_NODE) {
                  node = node.firstChild;
                  levels++;
                }
                if (levels !== depth || node.textContent !== "x") failures.push("depth " + levels);
                document.title = failures.join("\\n") || "ok";
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func getCueAsHTMLReturnsAFragmentOfTheCueTextTree() async throws {
        let page = Page(
            html: """
                <script>
                const cue = new VTTCue(0, 1,
                  "<c.a.b>x</c><v Bob  Smith>hi &amp; &lt;<i>t</i></v><lang en>l</lang>" +
                  "<ruby>r<rt>t</rt></ruby><00:01.500>z<unknown>u</unknown>");
                const fragment = cue.getCueAsHTML();
                const timestamp = fragment.childNodes[4];
                const host = document.createElement("div");
                host.appendChild(fragment);
                document.title = [
                  host.innerHTML,
                  timestamp.nodeType === Node.PROCESSING_INSTRUCTION_NODE,
                  timestamp.target, timestamp.data,
                  host.firstChild.ownerDocument === document
                ].join("|");
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == "<span class=\"a b\">x</span><span title=\"Bob Smith\">hi &amp; &lt;<i>t</i></span>"
                + "<span lang=\"en\">l</span><ruby>r<rt>t</rt></ruby><?timestamp 00:00:01.500?>zu|true|timestamp|00:00:01.500|true"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func vttRegionInterfaceValidatesPropertiesAndAssociatesWithVTTCue() async throws {
        let page = Page(
            html: """
                <script>
                function expectErr(name, run) {
                  try { run(); return false; } catch (e) { return e.name === name; }
                }

                const r = new VTTRegion();
                const defaults = [
                  r instanceof VTTRegion,
                  Object.prototype.toString.call(r) === "[object VTTRegion]",
                  r.id === "",
                  r.width === 100,
                  r.lines === 3,
                  r.regionAnchorX === 0,
                  r.regionAnchorY === 100,
                  r.viewportAnchorX === 0,
                  r.viewportAnchorY === 100,
                  r.scroll === "",
                ];

                r.id = "lower-third";
                r.width = 45.5;
                r.lines = 5.9;
                r.regionAnchorX = 10;
                r.regionAnchorY = 90;
                r.viewportAnchorX = 25;
                r.viewportAnchorY = 80;
                r.scroll = "up";
                r.scroll = "invalid"; // Web IDL enum setter ignores invalid values

                const mutated = [
                  r.id === "lower-third",
                  r.width === 45.5,
                  r.lines === 5,
                  r.regionAnchorX === 10,
                  r.regionAnchorY === 90,
                  r.viewportAnchorX === 25,
                  r.viewportAnchorY === 80,
                  r.scroll === "up",
                ];

                r.scroll = "";
                const scrollReset = r.scroll === "";

                const validation = [
                  expectErr("TypeError", () => VTTRegion()),
                  expectErr("IndexSizeError", () => { r.width = -0.1; }),
                  expectErr("IndexSizeError", () => { r.width = 100.1; }),
                  expectErr("TypeError", () => { r.width = NaN; }),
                  expectErr("TypeError", () => { r.width = Infinity; }),
                  expectErr("IndexSizeError", () => { r.regionAnchorX = -1; }),
                  expectErr("IndexSizeError", () => { r.regionAnchorY = 101; }),
                  expectErr("IndexSizeError", () => { r.viewportAnchorX = -5; }),
                  expectErr("IndexSizeError", () => { r.viewportAnchorY = 120; }),
                  expectErr("TypeError", () => { r.viewportAnchorX = -Infinity; }),
                  expectErr("TypeError", () => Object.getOwnPropertyDescriptor(VTTRegion.prototype, "width").get.call({})),
                ];

                const cue = new VTTCue(0, 2, "Hi");
                const initialNull = cue.region === null;
                cue.region = r;
                const assigned = cue.region === r;
                cue.region = null;
                const clearedNull = cue.region === null;
                cue.region = r;
                cue.region = undefined;
                const clearedUndefined = cue.region === null;
                const invalidCueRegion = [
                  expectErr("TypeError", () => { cue.region = {}; }),
                  expectErr("TypeError", () => { cue.region = "lower-third"; }),
                  expectErr("TypeError", () => { cue.region = 42; }),
                ];

                document.title = [
                  ...defaults,
                  ...mutated,
                  scrollReset,
                  ...validation,
                  initialNull,
                  assigned,
                  clearedNull,
                  clearedUndefined,
                  ...invalidCueRegion,
                ].every(Boolean) ? "ok" : "fail";
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func webVTTParserParsesRegionBlocksAndAssociatesCuesOnTrackLoad() async throws {
        let vtt = """
            WEBVTT

            REGION
            id:main
            width:50% lines:2
            regionanchor:10%,90%
            viewportanchor:15%,85%
            scroll:up

            REGION
            id:main
            width:40%
            lines:4
            regionanchor:0%,100%
            viewportanchor:10%,90%
            scroll:up

            REGION
            width:25%

            REGION
            id:bad
            width:120%
            lines:abc
            regionanchor:10%,200%
            viewportanchor:-5%,50%
            scroll:down

            00:00.000 --> 00:02.000 region:main
            First in main

            00:02.000 --> 00:04.000 region:main
            Second in main

            00:04.000 --> 00:06.000 region:main line:10%
            Dropped by line

            00:06.000 --> 00:08.000 region:bad
            Defaults preserved

            REGION
            id:late
            width:60%

            00:08.000 --> 00:10.000 region:late
            Late region ignored
            """
        let doc = WebVTTParser.parseDocument(vtt)
        #expect(doc.regions.count == 2)
        #expect(doc.regions[0].id == "main")
        #expect(doc.regions[0].width == 40)
        #expect(doc.regions[0].lines == 4)
        #expect(doc.regions[0].regionAnchorX == 0)
        #expect(doc.regions[0].regionAnchorY == 100)
        #expect(doc.regions[0].viewportAnchorX == 10)
        #expect(doc.regions[0].viewportAnchorY == 90)
        #expect(doc.regions[0].scroll == .up)
        #expect(doc.regions[1].id == "bad")
        #expect(doc.regions[1].width == 100)
        #expect(doc.regions[1].lines == 3)
        #expect(doc.regions[1].scroll == .none)
        #expect(doc.cues.count == 5)
        #expect(doc.cues[0].regionIndex == 0)
        #expect(doc.cues[1].regionIndex == 0)
        #expect(doc.cues[2].regionIndex == nil)
        #expect(doc.cues[3].regionIndex == 1)
        #expect(doc.cues[4].regionIndex == nil)

        let encoded = Data(vtt.utf8).base64EncodedString()
        let session = BrowserSession()
        let page = Page(
            html: """
                <video id="v">
                  <track id="t" kind="captions" default src="data:text/vtt;base64,\(encoded)">
                </video>
                <script>
                const t = document.getElementById("t");
                t.addEventListener("load", () => {
                  const cues = t.track.cues;
                  const r0 = cues[0].region;
                  const r1 = cues[1].region;
                  const r3 = cues[3].region;
                  document.title = [
                    cues.length === 5,
                    r0 instanceof VTTRegion,
                    r0 === r1,
                    r0.id === "main",
                    r0.width === 40,
                    r0.lines === 4,
                    r0.regionAnchorX === 0 && r0.regionAnchorY === 100,
                    r0.viewportAnchorX === 10 && r0.viewportAnchorY === 90,
                    r0.scroll === "up",
                    cues[2].region === null,
                    r3 instanceof VTTRegion && r3.id === "bad" && r3.width === 100 && r3.lines === 3 && r3.scroll === "",
                    cues[4].region === null,
                  ].every(Boolean) ? "ok" : "fail";
                });
                </script>
                """,
            url: URL(string: "https://media.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        for _ in 0..<20 {
            if page.title == "ok" || page.title == "fail" { break }
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }
}
