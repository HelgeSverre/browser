import CoreGraphics
import DOM
import Foundation
import Synchronization

/// One document owns the selection and the outstanding request. Only immutable
/// URLs, policy and transport state cross into the asynchronous decoder.
final class DocumentIcons {
    private let resources: Resources
    private let policy: ScriptPolicy
    private let pixels: Int
    private var candidates: IconCandidates?
    private var last: [URL]?
    private var loading: Task<Void, Never>?
    final class Updates: Sendable {
        private let channel = AsyncStream<CGImage?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private let generation = Mutex<UInt64>(0)
        var stream: AsyncStream<CGImage?> { channel.stream }

        /// A decoder may have finished by the time cancellation reaches it.
        /// Serialize accepting a new selection with publishing its result.
        func beginSelection() -> @Sendable (CGImage?) -> Void {
            let id = generation.withLock {
                $0 &+= 1
                return $0
            }
            return { [self] image in
                generation.withLock { current in
                    if current == id { channel.continuation.yield(image) }
                }
            }
        }

        func finish() { channel.continuation.finish() }
    }

    private let output = Updates()
    var updates: AsyncStream<CGImage?> { output.stream }

    init(resources: Resources, policy: ScriptPolicy, scale: Double) {
        self.resources = resources
        self.policy = policy
        pixels = Int(exactly: (16 * max(1, scale)).rounded(.up)) ?? 16
    }

    func close() {
        loading?.cancel()
        loading = nil
        output.finish()
    }

    func update(in elements: [Node], url: URL, base: URL, width: Double) {
        let new = IconCandidates(in: elements, documentURL: url, baseURL: base)
        guard candidates != new else { return }
        candidates = new
        select(from: new, width: width)
    }

    func resize(to width: Double) {
        guard let candidates, candidates.dependsOnWidth else { return }
        select(from: candidates, width: width)
    }

    private func select(from candidates: IconCandidates, width: Double) {
        let urls = candidates.urls(
            viewportWidth: width,
            preferences: policy.mediaPreferences,
            targetPixels: pixels,
            policy: policy.iconRequestPolicy,
            allowFallback: true
        )
        guard urls != last else { return }
        last = urls
        let publish = output.beginSelection()
        loading?.cancel()
        loading = Task(priority: .utility) { @Sendable [resources, policy, pixels] in
            let image = await Self.load(urls, resources: resources, policy: policy, pixels: pixels)
            publish(image)
        }
    }

    func declared(in elements: [Node], url: URL, base: URL, width: Double) async throws -> CGImage? {
        let urls = IconCandidates(in: elements, documentURL: url, baseURL: base).urls(
            viewportWidth: width,
            preferences: policy.mediaPreferences,
            targetPixels: pixels,
            policy: policy.iconRequestPolicy,
            allowFallback: false
        )
        let image = await Self.load(urls, resources: resources, policy: policy, pixels: pixels)
        try Task.checkCancellation()
        return image
    }

    private static func load(_ urls: [URL], resources: Resources, policy: ScriptPolicy, pixels: Int) async
        -> CGImage?
    {
        for url in urls {
            guard !Task.isCancelled else { break }
            guard let file = try? await resources.image(url, policy: policy), !Task.isCancelled else {
                continue
            }
            if let image = IconDecoder.decode(file.data, mediaType: file.mimeType, targetPixels: pixels) {
                return image
            }
        }
        return nil
    }
}
