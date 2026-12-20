import AVFoundation
import Foundation
import Networking
import UniformTypeIdentifiers

/// An AVFoundation asset whose bytes are always obtained through the browsing
/// session. The custom scheme keeps AVFoundation from making its own requests,
/// which would bypass the document's CSP, redirect policy and cookie jar.
final class VideoResource {
    let asset: AVURLAsset

    // AVAssetResourceLoader retains its delegate weakly.
    private let loader: Loader

    init(
        url: URL,
        session: BrowserSession,
        policy: ResourceRequestPolicy,
        blob: BlobURLStore.Blob? = nil
    ) throws {
        let response: Response?
        if url.scheme == "blob", let blob, let local = blob.response(url: url, range: nil) {
            // Selection already resolved the URL in the document's partition
            // and checked media-src. Keep that snapshot if the URL is revoked.
            response = local
        } else {
            guard policy.allows(url) else { throw BrowserSessionError.policyRejected }
            switch url.scheme?.lowercased() {
            case "http", "https", "file", "data": break
            default: throw BrowserSessionError.unsupportedScheme(url.scheme)
            }
            response = nil
        }
        let loader = Loader(url: url, session: session, policy: policy, response: response)
        self.loader = loader
        asset = AVURLAsset(
            url: loader.assetURL,
            options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ]
        )
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
    }
}

extension VideoResource {
    // Delegate calls only register or cancel tasks. One task exclusively responds
    // to each request. The task registry and cached response share the lock.
    fileprivate final class Loader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
        private struct Request: @unchecked Sendable {
            let value: AVAssetResourceLoadingRequest
        }
        let assetURL: URL
        let queue = DispatchQueue(label: "browser.video-resource-loader")

        private let sourceURL: URL
        private let session: BrowserSession
        private let policy: ResourceRequestPolicy
        private let documentURL: URL
        private let lock = NSLock()
        private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        private var localResponse: Response?

        init(url: URL, session: BrowserSession, policy: ResourceRequestPolicy, response: Response?) {
            sourceURL = url
            self.session = session
            self.policy = policy
            localResponse = response
            // ScriptPolicy's media boundary carries the document URL. A
            // standalone policy has no document context, so it is limited to
            // a same-URL request with no inherited cookie or file authority.
            documentURL = policy.documentURL ?? url
            assetURL = URL(string: "browser-media://resource/")!
                .appending(path: UUID().uuidString)
                .appendingPathExtension(url.pathExtension.isEmpty ? "mp4" : url.pathExtension)
        }

        func resourceLoader(
            _ resourceLoader: AVAssetResourceLoader,
            shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
        ) -> Bool {
            // There is one initial custom URL. A manifest can only refer to
            // further resources once their URL mapping is deliberately added;
            // never turn an arbitrary AVFoundation URL into a network request.
            guard loadingRequest.request.url == assetURL else { return false }
            let identifier = ObjectIdentifier(loadingRequest)
            let request = Request(value: loadingRequest)
            lock.withLock {
                tasks[identifier] = Task { [weak self] in
                    guard let self else { return }
                    await fulfill(request.value)
                    _ = lock.withLock { tasks.removeValue(forKey: identifier) }
                }
            }
            return true
        }

        func resourceLoader(
            _ resourceLoader: AVAssetResourceLoader,
            didCancel loadingRequest: AVAssetResourceLoadingRequest
        ) {
            let task = lock.withLock { tasks.removeValue(forKey: ObjectIdentifier(loadingRequest)) }
            task?.cancel()
        }

        private func fulfill(_ request: AVAssetResourceLoadingRequest) async {
            do {
                let dataRequest = request.dataRequest
                let offset = dataRequest?.currentOffset ?? 0
                let length = Int64(dataRequest?.requestedLength ?? 1)
                guard offset >= 0, length > 0, offset <= Int64.max - length else {
                    throw URLError(.badURL)
                }
                let range = offset..<(offset + length)
                if sourceURL.isWebAddress {
                    try await stream(request, range: range)
                } else {
                    let response = try await cachedLocalResponse()
                    setContentInformation(on: request, response: response, length: Int64(response.data.count))
                    if let dataRequest {
                        let start = min(response.data.count, Int(range.lowerBound))
                        let end = min(response.data.count, Int(range.upperBound))
                        if end > start { dataRequest.respond(with: response.data[start..<end]) }
                    }
                }
                try Task.checkCancellation()
                request.finishLoading()
            } catch {
                if !Task.isCancelled { request.finishLoading(with: error) }
            }
        }

        /// Await each body chunk only after delivering the previous one, keeping
        /// the networking layer's backpressure even when the decoder is slow.
        private func stream(_ request: AVAssetResourceLoadingRequest, range: Range<Int64>) async throws {
            let stream = try await session.fetchMediaRange(
                sourceURL,
                from: documentURL,
                requestPolicy: policy,
                range: range
            )
            defer { stream.cancel() }
            let response = stream.head
            var skip: Int64 = 0
            switch response.status {
            case 206:
                guard let value = response.headerValues(for: "content-range").first,
                    let slash = value.lastIndex(of: "/"),
                    value.hasPrefix("bytes \(range.lowerBound)-"),
                    let length = Int64(value[value.index(after: slash)...]), length > range.lowerBound
                else { throw URLError(.badServerResponse) }
                setContentInformation(on: request, response: response, length: length)
            case 200:
                // The server ignored Range. Its response starts at byte zero.
                skip = range.lowerBound
                setContentInformation(on: request, response: response, length: response.contentLength)
            default:
                throw URLError(.badServerResponse)
            }
            guard let dataRequest = request.dataRequest else { return }
            var remaining = range.upperBound - range.lowerBound
            while remaining > 0, let chunk = try await stream.next() {
                try Task.checkCancellation()
                let discard = min(skip, Int64(chunk.count))
                skip -= discard
                let bytes = chunk.dropFirst(Int(discard)).prefix(Int(remaining))
                if !bytes.isEmpty {
                    dataRequest.respond(with: bytes)
                    remaining -= Int64(bytes.count)
                }
            }
        }

        private func cachedLocalResponse() async throws -> Response {
            let cached = lock.withLock { localResponse }
            if let cached { return cached }
            // Resources owns file-boundary validation and data URL MIME checks.
            let response = try await Resources(base: documentURL, session: session).video(
                sourceURL.absoluteString,
                policy: policy
            )
            lock.withLock { localResponse = response }
            return response
        }

        private func setContentInformation(
            on request: AVAssetResourceLoadingRequest,
            response: Response,
            length: Int64?
        ) {
            guard let information = request.contentInformationRequest else { return }
            let type =
                response.mimeType.flatMap { UTType(mimeType: $0) }
                ?? UTType(filenameExtension: sourceURL.pathExtension)
            information.contentType = type?.identifier
            information.isByteRangeAccessSupported = response.status == 206 || !sourceURL.isWebAddress
            if let length { information.contentLength = length }
        }
    }
}
