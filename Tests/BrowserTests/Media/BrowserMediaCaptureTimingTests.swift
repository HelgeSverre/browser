import CoreMedia
import Testing

@testable import Browser

@Suite("Native media capture timing")
struct BrowserMediaCaptureTimingTests {
    @Test(arguments: [15.0, 24.0, 30.0])
    func frameDurationStaysWithinNativeRationalBounds(rate: Double) throws {
        let minimum = CMTime(value: 1, timescale: 30)
        let maximum = CMTime(value: 1, timescale: 15)
        let duration = try #require(
            BrowserMediaCaptureTiming.frameDuration(for: rate, minimum: minimum, maximum: maximum)
        )
        #expect(minimum...maximum ~= duration)
        #expect(abs(1 / duration.seconds - rate) < 0.000_001)
    }

}
