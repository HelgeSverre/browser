import Foundation
import Web

enum TabAudio: Sendable {
    case silent, playing, muted
}

/// The document owns playback. Preserve the order of its callbacks when crossing
/// from the content actor to the main actor, including rapid play/pause changes.
struct AudioUpdates: Sendable {
    let document: ObjectIdentifier
    let states: AsyncStream<TabAudio>

    init(page: Page) {
        document = ObjectIdentifier(page.document)
        let (stream, continuation) = AsyncStream<TabAudio>.makeStream(bufferingPolicy: .bufferingNewest(1))
        states = stream
        page.observeAudio { playing, muted in
            continuation.yield(muted ? .muted : playing ? .playing : .silent)
        }
    }
}
