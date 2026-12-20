#if DEBUG
    import CoreVideo
    import ScreenCaptureKit
    import Testing

    @testable import Browser

    @Suite("Native display capture")
    struct BrowserDisplayCaptureTests {
        @Test func configuresVideoOnlyBGRAFramesForTheRTCVideoPipeline() {
            let configuration = BrowserDisplayCaptureSource.configuration()

            #expect(configuration.capturesAudio == false)
            #expect(configuration.pixelFormat == kCVPixelFormatType_32BGRA)
        }
    }
#endif
