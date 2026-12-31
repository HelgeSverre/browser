#if DEBUG
    import CoreMedia
    import CoreVideo
    import Foundation
    import Profile
    import ScreenCaptureKit
    import Synchronization
    import Testing
    import Web
    import WebRTC

    @testable import Browser

    @Suite("Native display capture")
    struct BrowserDisplayCaptureTests {
        @Test func capturesBGRAFramesAndSoundOnlyWhenItGoesAlong() {
            let silent = BrowserDisplayCaptureSource.configuration()
            #expect(silent.capturesAudio == false)
            #expect(silent.pixelFormat == kCVPixelFormatType_32BGRA)

            let audible = BrowserDisplayCaptureSource.configuration(
                audio: DisplayAudio(excludesBrowser: true)
            )
            #expect(audible.capturesAudio)
            #expect(audible.excludesCurrentProcessAudio)
            #expect(audible.sampleRate == 48_000)
            #expect(audible.channelCount == 1)
            #expect(audible.pixelFormat == kCVPixelFormatType_32BGRA)
            #expect(
                !BrowserDisplayCaptureSource.configuration(audio: DisplayAudio()).excludesCurrentProcessAudio
            )
        }

        /// A buffer of 32-bit float samples as ScreenCaptureKit delivers them, all channels in turn.
        private func buffer(_ samples: [Float], channels: Int) throws -> CMSampleBuffer {
            var format = AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(4 * channels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(4 * channels),
                mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var description: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: nil,
                asbd: &format,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &description
            )
            let bytes = samples.count * 4
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: nil,
                blockLength: bytes,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: bytes,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block
            )
            let data = try #require(block)
            try samples.withUnsafeBytes { raw in
                try #require(
                    CMBlockBufferReplaceDataBytes(
                        with: try #require(raw.baseAddress),
                        blockBuffer: data,
                        offsetIntoDestination: 0,
                        dataLength: bytes
                    ) == kCMBlockBufferNoErr
                )
            }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil,
                dataBuffer: data,
                formatDescription: try #require(description),
                sampleCount: samples.count / channels,
                presentationTimeStamp: CMTime(value: 0, timescale: 48_000),
                packetDescriptions: nil,
                sampleBufferOut: &sample
            )
            return try #require(sample)
        }

        @Test func theComputersSoundBecomesOneChannelOfSixteenBitSamples() throws {
            // Two channels are averaged; values beyond full scale are held at it.
            let stereo = try buffer([1, 1, -1, -1, 0.5, -0.5, 0.25, 0.75, 2, 2], channels: 2)
            #expect(BrowserDisplayAudioSource.monoSamples(from: stereo) == [32767, -32767, 0, 16384, 32767])
            let mono = try buffer([0, 0.5, -0.5], channels: 1)
            #expect(BrowserDisplayAudioSource.monoSamples(from: mono) == [0, 16384, -16384])

            // A listener gets the frame; after the track stops it gets nothing and the end is told once.
            let source = BrowserDisplayAudioSource()
            let received = Mutex<[Int]>([])
            let ended = Mutex(0)
            _ = source.addRawFrameHandler { frame in
                if case .audio(let pcm, _) = frame { received.withLock { $0.append(pcm.samples.count) } }
            }
            _ = source.addEndHandler { ended.withLock { $0 += 1 } }
            source.receive(mono)
            source.stop()
            source.receive(mono)
            source.end()
            #expect(received.withLock { $0 } == [3])
            #expect(ended.withLock { $0 } == 1)
        }

        @Test func onlyARefusalByMacOSCanBeTriedAgain() {
            let declined = NSError(
                domain: SCStreamErrorDomain,
                code: SCStreamError.Code.userDeclined.rawValue
            )
            let other = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStart.rawValue)
            #expect(BrowserDisplayCaptureSource.failure(for: declined) == .denied)
            #expect(BrowserDisplayCaptureSource.failure(for: other) == .unavailable)
            #expect(BrowserDisplayCaptureSource.failure(for: nil) == .unavailable)
        }
    }

    /// Stands in for the system picker under the broker and counts what the broker asks of it.
    @MainActor private final class SystemPicker: SystemSharingPicker {
        var opened = 0
        var released = 0
        func open(reportingTo observer: any SCContentSharingPickerObserver, changing stream: SCStream?) {
            opened += 1
        }
        func release(_ observer: any SCContentSharingPickerObserver) { released += 1 }
    }

    @MainActor @Suite("A macOS picker left open")
    struct LeftoverPickerTests {
        private let system = SystemPicker()
        private let replies = Replies()

        private func ask(_ broker: BrowserDisplayPickerBroker) -> UUID {
            let id = UUID()
            let begun = broker.begin(id: id, audio: { nil }) { [replies] in replies.record($0) }
            #expect(begun)
            return id
        }

        @Test func aRequestThatEndsLeavesThePickerOpenUntilTheUserClosesIt() {
            let broker = BrowserDisplayPickerBroker(system: system)
            #expect(!broker.isLeftOpen)
            let first = ask(broker)
            #expect(!broker.isLeftOpen, "A page is waiting for the picker.")

            // The page goes away. The picker cannot be closed, so it stays and keeps reporting.
            broker.cancel(id: first)
            #expect(replies.all == ["cancelled"])
            #expect(broker.isLeftOpen)
            #expect(system.released == 0)

            broker.pickerCancelled()
            #expect(!broker.isLeftOpen)
            #expect(system.released == 1)
            #expect(replies.all == ["cancelled"], "Nobody was waiting for the close.")
        }

        @Test func aPickerLeftOpenAnswersThePageThatAsksNextOrIsDismissedByTheUser() {
            let broker = BrowserDisplayPickerBroker(system: system)
            broker.cancel(id: ask(broker))
            #expect(broker.isLeftOpen)

            // Another page asks: the open picker is its picker now.
            let second = ask(broker)
            #expect(!broker.isLeftOpen)
            #expect(system.opened == 2)
            broker.forgetLeftover()
            #expect(system.released == 0, "A waiting request is never forgotten.")
            broker.cancel(id: second)

            // macOS may close the picker without a report, so the user can dismiss the notice.
            #expect(broker.isLeftOpen)
            broker.forgetLeftover()
            #expect(!broker.isLeftOpen)
            #expect(system.released == 1)
            #expect(replies.all == ["cancelled", "cancelled"])
        }
    }

    /// Stands in for the macOS picker: the test decides what the user picks.
    private final class Picker: DisplaySurfacePicker, Sendable {
        private struct State {
            var begun: [UUID] = []
            var cancelled: [UUID] = []
            var completion: BrowserDisplayCapture.Completion?
            var audio: (@MainActor @Sendable () -> DisplayAudio?)?
        }

        private let state = Mutex(State())
        var begun: Int { state.withLock { $0.begun.count } }
        var cancelled: Int { state.withLock { $0.cancelled.count } }

        @MainActor func begin(
            id: UUID,
            audio: @escaping @MainActor @Sendable () -> DisplayAudio?,
            completion: @escaping BrowserDisplayCapture.Completion
        ) -> Bool {
            state.withLock {
                $0.begun.append(id)
                $0.completion = completion
                $0.audio = audio
            }
            return true
        }

        /// Whether the computer's sound would go along with what the user picks now.
        @MainActor var audio: DisplayAudio? { state.withLock { $0.audio }?() }

        @MainActor func cancel(id: UUID) { state.withLock { $0.cancelled.append(id) } }

        /// What the user picks when asked to share something else. Nil cancels.
        let swap = Mutex<SharedSurface?>(nil)

        @MainActor func change(_ source: any SharedSurfaceSource) -> Bool {
            guard let source = source as? Surface else { return false }
            if let picked = swap.withLock({ $0 }) { source.show(picked) }
            return true
        }

        /// The picker closes with `result`.
        func finish(_ result: Result<ScriptDisplayCaptureResult, any Error>) {
            let completion = state.withLock { state -> BrowserDisplayCapture.Completion? in
                defer { state.completion = nil }
                return state.completion
            }
            completion?(result)
        }
    }

    private final class Surface: SharedSurfaceSource, Sendable {
        private let shown: Mutex<SharedSurface>
        var surface: SharedSurface { shown.withLock { $0 } }
        private let handlers = Mutex<[UUID: @Sendable () -> Void]>([:])

        init(_ surface: SharedSurface) { shown = Mutex(surface) }

        private let changed = Mutex<(@Sendable () -> Void)?>(nil)

        func show(_ surface: SharedSurface) {
            shown.withLock { $0 = surface }
            changed.withLock { $0 }?()
        }

        func onSurfaceChange(_ handler: @escaping @Sendable () -> Void) { changed.withLock { $0 = handler } }

        func stop() {
            let ended = handlers.withLock { handlers -> [@Sendable () -> Void] in
                defer { handlers.removeAll() }
                return Array(handlers.values)
            }
            for handler in ended { handler() }
        }

        func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? {
            let token = UUID()
            handlers.withLock { $0[token] = handler }
            return token
        }

        func removeEndHandler(_ token: UUID) { handlers.withLock { _ = $0.removeValue(forKey: token) } }
        var audioSettings: ScriptAudioSettings? { nil }
        func configureAudio(_ settings: ScriptAudioSettings) throws {}
        var videoSettings: ScriptVideoSettings? { nil }
        func configureVideo(_ settings: ScriptVideoSettings) throws {}
    }

    /// What the page was told, from whichever thread told it.
    private final class Replies: Sendable {
        private let received = Mutex<[String]>([])
        /// A page keeps what it was given. A result nobody keeps stops its source.
        private let kept = Mutex<[ScriptDisplayCaptureResult]>([])
        var all: [String] { received.withLock { $0 } }

        func record(_ result: Result<ScriptDisplayCaptureResult, any Error>) {
            switch result {
            case .success(let capture):
                kept.withLock { $0.append(capture) }
                received.withLock { $0.append("shared \(capture.label)") }
            case .failure(let error):
                received.withLock { $0.append("\(error)") }
            }
        }
    }

    @MainActor @Suite("Sharing a window or screen")
    struct DisplayCaptureFlowTests {
        let site = "https://example.test"
        let permissions = TabPermissions(remembered: UserProfile().permissions)
        private let picker = Picker()
        private let replies = Replies()

        private func capture() -> BrowserDisplayCapture {
            BrowserDisplayCapture(permissions: permissions, picker: picker)
        }

        /// A page asks, and the test waits until the picker is open.
        private func ask(_ capture: BrowserDisplayCapture) async {
            let opened = picker.begun
            capture.requestDisplayCapture(site: site) { [replies] in replies.record($0) }
            await eventually { picker.begun > opened }
        }

        private func pick(_ surface: SharedSurface) -> Surface {
            let source = Surface(surface)
            picker.finish(.success(ScriptDisplayCaptureResult(label: "Screen", source: source)))
            return source
        }

        @Test(arguments: [
            SharedSurface(kind: .window, name: "Notes", owner: "Editor"), SharedSurface(kind: .screen),
        ])
        func theRequestWaitsWhileThePickerIsOpenAndSharingLastsUntilTheSourceEnds(surface: SharedSurface)
            async throws
        {
            let capture = capture()
            await ask(capture)
            let request = try #require(permissions.pending.first)
            #expect(request.origin == site)
            #expect(request.capabilities == [.screen])
            guard case .surface(.choosing) = request.kind else {
                Issue.record("The request should wait for the picker.")
                return
            }
            #expect(permissions.live.isEmpty, "Nothing is shared before the user picks.")
            #expect(replies.all.isEmpty)

            let source = pick(surface)
            await eventually { permissions.pending.isEmpty }
            #expect(replies.all == ["shared Screen"], "The page learns no name of what was picked.")
            #expect(permissions.live.map(\.capability) == [.screen])
            #expect(capture.shared == [surface])

            // The source ends when the shared window closes or macOS stops the stream.
            source.stop()
            #expect(permissions.live.isEmpty)
            #expect(capture.shared.isEmpty)
        }

        @Test func aRequestTheTabDropsReleasesThePickerAndLeavesNothingShared() async throws {
            let capture = capture()
            await ask(capture)
            permissions.dismiss(try #require(permissions.pending.first))
            #expect(replies.all == ["cancelled"])
            await eventually { picker.cancelled == 1 }
            #expect(permissions.pending.isEmpty)
            #expect(permissions.live.isEmpty)

            // A choice that arrives after the cancel is dropped, and its source is stopped.
            let late = pick(SharedSurface(kind: .screen))
            #expect(permissions.live.isEmpty)
            #expect(capture.shared.isEmpty)
            #expect(replies.all == ["cancelled"])
            _ = late

            // Every request gets a picker of its own.
            await ask(capture)
            #expect(picker.begun == 2)
        }

        @Test func cancellingInThePickerRefusesThePageAndTheRequestLeaves() async {
            let capture = capture()
            await ask(capture)
            picker.finish(.failure(ScriptDisplayCaptureError.cancelled))
            await eventually { permissions.pending.isEmpty }
            #expect(replies.all == ["cancelled"])
            #expect(picker.cancelled == 0)
            #expect(permissions.live.isEmpty)
        }

        @Test func aRefusalByMacOSKeepsThePageWaitingUntilTheUserTriesAgainOrCancels() async throws {
            let capture = capture()
            await ask(capture)
            picker.finish(.failure(ScriptDisplayCaptureError.denied))
            await eventually {
                if case .surface(.withheld) = permissions.pending.first?.kind { true } else { false }
            }
            let request = try #require(permissions.pending.first)
            #expect(replies.all.isEmpty, "The page is not answered while the user can still try again.")
            #expect(permissions.live.isEmpty)

            // Trying again opens the picker anew: nothing is reused from the refused attempt.
            permissions.retry(request)
            await eventually { picker.begun == 2 }
            #expect(permissions.pending.count == 1)
            guard case .surface(.choosing) = request.kind else {
                Issue.record("The request should wait for the picker again.")
                return
            }
            _ = pick(SharedSurface(kind: .application, name: "Editor"))
            await eventually { permissions.pending.isEmpty }
            #expect(replies.all == ["shared Screen"])
            #expect(capture.shared == [SharedSurface(kind: .application, name: "Editor")])

            // A second request that macOS refuses can also be given up.
            capture.stopSources()
            await ask(capture)
            picker.finish(.failure(ScriptDisplayCaptureError.denied))
            await eventually {
                if case .surface(.withheld) = permissions.pending.first?.kind { true } else { false }
            }
            permissions.dismiss(try #require(permissions.pending.first))
            #expect(replies.all == ["shared Screen", "cancelled"])
            #expect(picker.cancelled == 0, "No picker is open after a refusal.")
            #expect(permissions.live.isEmpty)
        }

        @Test func sharingSomethingElseKeepsTheTrackAndCancellingKeepsTheShare() async {
            let capture = capture()
            #expect(!capture.canChangeShared, "Nothing is shared yet.")
            await ask(capture)
            #expect(!capture.canChangeShared, "The picker is taken by the request.")
            let source = pick(SharedSurface(kind: .window, name: "Notes", owner: "Editor"))
            await eventually { permissions.pending.isEmpty }
            #expect(capture.canChangeShared)

            // The user closes the picker without choosing: the share goes on as it was.
            capture.changeShared()
            #expect(capture.shared == [SharedSurface(kind: .window, name: "Notes", owner: "Editor")])

            // The user picks a screen: the same source shows it, and the page is told nothing.
            picker.swap.withLock { $0 = SharedSurface(kind: .screen) }
            capture.changeShared()
            #expect(capture.shared == [SharedSurface(kind: .screen)])
            #expect(source.surface == SharedSurface(kind: .screen))
            #expect(permissions.live.map(\.capability) == [.screen])
            #expect(replies.all == ["shared Screen"])
            #expect(picker.begun == 1, "The page did not ask again.")
        }

        @Test func theComputersSoundGoesAlongOnlyWhenThePageAskedAndTheUserTurnedItOn() async throws {
            let capture = capture()
            // A page that did not ask is never offered sound.
            await ask(capture)
            var request = try #require(permissions.pending.first)
            #expect(!request.offersAudio)
            permissions.shareAudio(true, with: request)
            #expect(picker.audio == nil)
            picker.finish(.failure(ScriptDisplayCaptureError.cancelled))
            await eventually { permissions.pending.isEmpty }

            // A page that asked gets it only after the user turns it on, and each request starts off.
            for _ in 0..<2 {
                let opened = picker.begun
                capture.requestDisplayCapture(
                    site: site,
                    options: ScriptDisplayCaptureOptions(audio: true, excludesOwnAudio: true)
                ) { [replies] in replies.record($0) }
                await eventually { picker.begun > opened }
                request = try #require(permissions.pending.first)
                #expect(request.offersAudio)
                #expect(!request.sharesAudio)
                #expect(picker.audio == nil)
                permissions.shareAudio(true, with: request)
                #expect(picker.audio == DisplayAudio(excludesBrowser: true))
                permissions.shareAudio(false, with: request)
                #expect(picker.audio == nil)
                permissions.shareAudio(true, with: request)
                picker.finish(.failure(ScriptDisplayCaptureError.cancelled))
                await eventually { permissions.pending.isEmpty }
            }
        }

        @Test func leavingThePageEndsTheRequestAndWhatIsShared() async {
            let capture = capture()
            await ask(capture)
            _ = pick(SharedSurface(kind: .window))
            await eventually { permissions.pending.isEmpty }
            await ask(capture)
            #expect(permissions.pending.count == 1)

            capture.cancelAll()
            #expect(replies.all == ["shared Screen", "cancelled"])
            #expect(permissions.live.isEmpty)
            await eventually { permissions.pending.isEmpty && picker.cancelled == 1 }
            #expect(permissions.pending.isEmpty)
        }
    }
#endif
