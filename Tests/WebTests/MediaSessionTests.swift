import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct MediaSessionTests {
    private final class Provider: @unchecked Sendable, ScriptMediaCaptureProvider, ScriptMediaSessionProvider
    {
        private(set) var state: ScriptMediaSessionState?
        private(set) var updates = 0
        private(set) var perform: (@Sendable (ScriptMediaSessionAction) -> Void)?

        func updateMediaSession(
            _ state: ScriptMediaSessionState?,
            for document: UUID,
            perform: @escaping @Sendable (ScriptMediaSessionAction) -> Void
        ) {
            self.state = state
            self.perform = perform
            updates += 1
        }

        func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
            "denied"
        }

        func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
            -> [ScriptMediaDevice]
        { [] }

        func requestPermission(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            completion: @escaping (Bool) -> Void
        ) { completion(false) }

        func startCapture(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
        ) throws -> [(
            kind: ScriptMediaCaptureKind, deviceID: String, label: String,
            source: (any ScriptMediaCaptureSource)?
        )] { [] }
    }

    private func page(_ script: String) -> Page {
        Page(html: "<script>\(script)</script>", url: URL(string: "https://media.example.test/a/b")!)
    }

    @Test func sessionValidatesItsStateAndMetadata() async throws {
        let page = page(
            """
            const session = navigator.mediaSession;
            const failure = body => { try { body(); return 'none'; } catch (error) { return error.name; } };
            const metadata = new MediaMetadata({ title: 'Song', artwork: [{ src: 'c.png', sizes: '8x8' }] });
            const initial = [session.metadata, session.playbackState];
            session.metadata = metadata;
            session.playbackState = 'paused';
            session.playbackState = 'other';
            const position = state => failure(() => session.setPositionState(state));
            const image = metadata.artwork[0];
            document.title = [...initial, session.metadata === metadata, session.playbackState, metadata.title,
              metadata.artist === '', metadata.artwork === metadata.artwork, Object.isFrozen(metadata.artwork),
              Object.isFrozen(image), image.src, image.sizes, image.type === '',
              failure(() => { session.metadata = {}; }), failure(() => new MediaMetadata({ artwork: [{}] })),
              failure(() => { metadata.artwork = [{ src: 'https://[' }]; }), metadata.artwork.length,
              failure(() => session.setActionHandler('other', () => {})),
              failure(() => session.setActionHandler('play', {})),
              position({ duration: 9, position: 9 }), position({ duration: Infinity }), position({}),
              position({ position: 1 }), position({ duration: 9, position: 10 }), position({ duration: -1 }),
              position({ duration: NaN }), position({ duration: 9, playbackRate: 0 })].join('|');
            """
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "|none|true|paused|Song|true|true|true|true|https://media.example.test/a/c.png|8x8|true|"
                + "TypeError|TypeError|TypeError|1|TypeError|TypeError|none|none|none|"
                + "TypeError|TypeError|TypeError|TypeError|TypeError"
        )
    }

    @Test func hostReceivesTheSessionAndDrivesItsHandlers() async throws {
        let page = page(
            """
            const log = [];
            const metadata = new MediaMetadata({
              title: 'First',
              artwork: [{ src: 'data:,', sizes: '512x512' }, { sizes: '1x1', src: 'data:image/png;base64,' +
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==' }],
            });
            navigator.mediaSession.metadata = metadata;
            navigator.mediaSession.setPositionState({ duration: 60, position: 5, playbackRate: 2 });
            navigator.mediaSession.setActionHandler('seekto', details =>
              log.push(details.action, details.seekTime, 'seekOffset' in details, navigator.userActivation.isActive));
            navigator.mediaSession.setActionHandler('pause', () => log.push('pause'));
            navigator.mediaSession.setActionHandler('pause', null);
            metadata.title = 'Second';
            """
        )
        let provider = Provider()
        page.mediaCapture = provider
        let session = BrowserSession()
        try await page.prepare(session: session)
        let state = try #require(provider.state)
        #expect(state.title == "Second")
        #expect(state.actions == [.seekTo])
        #expect(state.position?.duration == 60 && state.position?.playbackRate == 2)

        let perform = try #require(provider.perform)
        perform(.init(.pause))
        perform(.init(.seekTo, seekTime: 30))
        let scripts = try #require(page.scripts)
        let deadline = ContinuousClock.now + .seconds(20)
        // The first image cannot be decoded, so the smaller one stands in.
        while try provider.state?.artwork == nil || scripts.context.evaluate("log.length").description == "0",
            .now < deadline
        {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(provider.state?.artwork?.width == 1)
        #expect(try scripts.context.evaluate("log.join()").description == "seekto,30,false,true")
        #expect(page.diagnostics.isEmpty)

        page.close()
        #expect(provider.state == nil)
        let updates = provider.updates
        perform(.init(.seekTo, seekTime: 1))
        #expect(provider.updates == updates)
    }
}
