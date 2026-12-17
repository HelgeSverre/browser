import Interface
import Testing

/// The largest difference between two colours in any one channel. Alpha is ignored.
func channelDelta(_ first: RGBA, _ second: RGBA) -> Int {
    max(
        abs(first.red8 - second.red8),
        abs(first.green8 - second.green8),
        abs(first.blue8 - second.blue8)
    )
}

/// Expects a rendered colour to match the expected one within a step in every channel.
func expectClose(
    _ measured: RGBA,
    _ expected: RGBA,
    _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let delta = channelDelta(measured, expected)
    #expect(delta <= 1, "\(what): measured \(measured), expected \(expected)", sourceLocation: sourceLocation)
}
