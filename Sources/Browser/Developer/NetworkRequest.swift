import Foundation
import Networking

/// One request of a tab as the shell shows it. Its shape follows the engine's `NetworkLog.Record`
/// field for field, so the adapter only copies.
///
/// Everything that comes from the network or the page is untrusted display text, already bounded
/// by the engine. The shell draws it as plain text and never reads it as markup, a link or
/// formatting, never logs it and never stores it.
struct NetworkRequest: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case document, styleSheet, script, image, font, fetch, other
    }

    enum State: Equatable, Sendable {
        case pending, finished
        /// Why the request failed. A reply with an error status is a failure that has a status.
        case failed(String)
        /// Which rule refused the request before it was sent.
        case blocked(String)
    }

    /// How long each part of the request took. A part that was not measured is nil.
    struct Timing: Equatable, Sendable {
        var queued, nameLookup, connect, secureHandshake, requestSent, waiting, download: Duration?
        /// Whether the request went over a connection that was already open.
        var reusedConnection: Bool?
    }

    /// What came back for a request, as far as it was kept.
    struct Body: Equatable, Sendable {
        var data: Data
        var mediaType: String?
        /// Whether `data` is only the start of what came back.
        var truncated = false
        var charset: String?
    }

    /// When the newest document reached each point, since it began to load.
    struct Milestones: Equatable, Sendable {
        var domContentLoaded, load: Duration?
    }

    let id: UInt64
    /// Counts the documents the tab has loaded. Times are measured from the start of this one.
    var navigationID: UInt64 = 0
    var address: String
    var method = "GET"
    /// The address of what asked for the request, or a few words when the user did.
    var initiator = ""
    var line: Int?
    var kind = Kind.other
    var state = State.pending
    var status: Int?
    var statusText, serverAddress, mediaType: String?
    var transferredSize = 0
    var decodedSize = 0
    var fromCache = false
    var requestHeaders: [String: [String]] = [:]
    var responseHeaders: [String: [String]] = [:]
    var start = Duration.zero
    var duration: Duration?
    var timing = Timing()
}

extension NetworkRequest {
    init(_ record: NetworkLog.Record) {
        let kind: Kind =
            switch record.kind {
            case .document: .document
            case .styleSheet: .styleSheet
            case .script: .script
            case .image: .image
            case .font: .font
            case .fetch: .fetch
            case .other: .other
            }
        let state: State =
            switch record.state {
            case .pending: .pending
            case .finished: .finished
            case .failed(let reason): .failed(reason)
            case .blocked(let reason): .blocked(reason)
            }
        self.init(
            id: record.id,
            navigationID: record.navigationID,
            address: record.address,
            method: record.method,
            initiator: record.initiator,
            line: record.line,
            kind: kind,
            state: state,
            status: record.status,
            statusText: record.statusText,
            serverAddress: record.serverAddress,
            mediaType: record.mediaType,
            transferredSize: record.transferredSize,
            decodedSize: record.decodedSize,
            fromCache: record.fromCache,
            requestHeaders: record.requestHeaders,
            responseHeaders: record.responseHeaders,
            start: record.start,
            duration: record.duration,
            timing: Timing(
                queued: record.timing.queued,
                nameLookup: record.timing.nameLookup,
                connect: record.timing.connect,
                secureHandshake: record.timing.secureHandshake,
                requestSent: record.timing.requestSent,
                waiting: record.timing.waiting,
                download: record.timing.download,
                reusedConnection: record.timing.reusedConnection
            )
        )
    }
}
