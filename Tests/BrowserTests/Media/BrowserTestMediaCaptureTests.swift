#if DEBUG
    import CoreVideo
    import Foundation
    import Testing
    import Web
    import WebRTC

    @testable import Browser

    @Suite("Synthetic local media inputs")
    struct BrowserTestMediaCaptureTests {
        @Test func simulatedDisplayIsFreshAndLocalOnly() async throws {
            let capture = BrowserTestMediaCapture(testing: true)
            defer { capture.revokeAll() }
            func request(_ site: String) async throws -> ScriptDisplayCaptureResult {
                try await withCheckedThrowingContinuation { continuation in
                    capture.requestDisplayCapture(site: site, options: ScriptDisplayCaptureOptions()) {
                        continuation.resume(with: $0)
                    }
                }
            }
            await #expect(throws: ScriptDisplayCaptureError.self) {
                try await request("https://example.test")
            }
            let first = try await request("http://localhost:8081")
            let next = try await request("http://localhost:8081")
            #expect(first.source !== next.source)
            #expect(first.source.videoSettings?.width == 640)
        }

        @Test(.timeLimit(.minutes(1)), arguments: [[], [Int16(123), -57, 0]])
        func limitsGeneratedInputsToLoopbackAndEmitsBothMediaKinds(samples input: [Int16]) async throws {
            let capture = BrowserTestMediaCapture(testing: true, samples: input)
            func page(_ origin: String) -> ScriptMediaRequester { .init(site: origin, origin: origin) }
            #expect(capture.permissionState(for: .video, requester: page("https://example.test")) == "denied")
            #expect(
                capture.permissionState(for: .video, requester: page("https://127.example.test")) == "denied"
            )
            #expect(
                capture.permissionState(for: .video, requester: page("http://127.0.0.1:8081")) == "granted"
            )

            let devices = try capture.devices(
                for: [.audio, .video],
                requester: page("http://localhost:8081")
            )
            #expect(devices.filter { $0.kind == .video }.count == 2)
            #expect(devices.filter { $0.kind == .audio }.count == 2)
            #expect(devices.contains { $0.facingMode == .user })
            #expect(devices.contains { $0.facingMode == .environment })

            let camera = try #require(devices.first { $0.kind == .video })
            let microphone = try #require(devices.first { $0.kind == .audio })
            let selections: [ScriptMediaCaptureKind: ScriptCaptureSelection] = [
                .video: .init(
                    deviceID: camera.deviceID,
                    video: .init(width: 640, height: 480, frameRate: 30)
                ),
                .audio: .init(deviceID: microphone.deviceID, audio: microphone.audioModes.first),
            ]
            let streams = try capture.startCapture(
                for: [.audio, .video],
                requester: page("http://localhost:8081"),
                selections: selections
            )
            defer { capture.revokeAll() }

            enum Sample: Sendable {
                case video(width: Int)
                case audio(rate: Int, samples: [Int16])
            }
            let (samples, continuation) = AsyncStream<Sample>.makeStream()
            defer { continuation.finish() }
            for stream in streams {
                let source = try #require(stream.source as? any ScriptMediaRawFrameSource)
                _ = source.addRawFrameHandler { frame in
                    switch frame {
                    case .video(let video):
                        continuation.yield(.video(width: CVPixelBufferGetWidth(video.pixelBuffer)))
                    case .audio(let pcm, _):
                        continuation.yield(
                            .audio(rate: Int(pcm.sampleRate), samples: Array(pcm.samples))
                        )
                    }
                }
            }
            var width: Int?
            var rate: Int?
            for await sample in samples {
                switch sample {
                case .video(let value): width = value
                case .audio(let value, let data):
                    rate = value
                    #expect(data.contains { $0 != 0 })
                    if !input.isEmpty {
                        #expect(Array(data.prefix(input.count * 2)) == input + input)
                    }
                }
                if width != nil, rate != nil { break }
            }
            #expect(width == 640)
            #expect(rate == 48_000)
        }
    }
#endif
