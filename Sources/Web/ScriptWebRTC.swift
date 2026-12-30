import DOM
import Foundation
import JavaScript
import WebRTC

final class ScriptRTCSessionDescription {
    let type: String
    let sdp: String

    init(type: String, sdp: String) {
        self.type = type
        self.sdp = sdp
    }
}

struct ParsedICECandidate {
    let foundation: String
    let component: String?
    let protocolName: String
    let priority: Int
    let address: String
    let port: Int
    let type: String
    let relatedAddress: String?
    let relatedPort: Int?
    let tcpType: String?
    let usernameFragment: String?

    /// RFC 8839 §5.1 (`candidate-attribute`) and RFC 6544 §4.5 (`tcp-type-ext`).
    static func parse(_ input: String) -> ParsedICECandidate? {
        guard input.hasPrefix("candidate:") else { return nil }
        let body = input.dropFirst("candidate:".count)
        guard !body.isEmpty else { return nil }
        let tokens = body.split(separator: " ", omittingEmptySubsequences: false)
        guard tokens.count >= 8, tokens.allSatisfy({ !$0.isEmpty }) else { return nil }

        let foundation = tokens[0]
        guard (1...32).contains(foundation.count), foundation.allSatisfy(isICEChar) else { return nil }

        guard let componentID = parseDigits(tokens[1], maxDigits: 5, range: 1...256) else { return nil }
        let component: String? =
            switch componentID {
            case 1: "rtp"
            case 2: "rtcp"
            default: nil
            }

        let transport = tokens[2]
        guard transport.allSatisfy(isTokenChar) else { return nil }
        let protocolName = transport.lowercased()

        guard let priority = parseDigits(tokens[3], maxDigits: 10, range: 1...2_147_483_647) else {
            return nil
        }

        let address = tokens[4]
        guard isConnectionAddress(address) else { return nil }

        guard let port = parseDigits(tokens[5], maxDigits: 5, range: 0...65535) else { return nil }

        guard tokens[6] == "typ" else { return nil }
        let candType = tokens[7].lowercased()
        guard ["host", "srflx", "prflx", "relay"].contains(candType) else { return nil }

        var index = 8
        var relatedAddress: String?
        var relatedPort: Int?
        if index < tokens.count, tokens[index] == "raddr" {
            guard index + 3 < tokens.count, tokens[index + 2] == "rport" else { return nil }
            let raddr = tokens[index + 1]
            guard isConnectionAddress(raddr),
                let rport = parseDigits(tokens[index + 3], maxDigits: 5, range: 0...65535)
            else { return nil }
            relatedAddress = String(raddr)
            relatedPort = rport
            index += 4
        } else if candType != "host" {
            return nil
        }

        var tcpType: String?
        if protocolName == "tcp" {
            if index < tokens.count, tokens[index] == "tcptype" {
                guard index + 1 < tokens.count else { return nil }
                let value = tokens[index + 1].lowercased()
                guard ["active", "passive", "so"].contains(value) else { return nil }
                tcpType = value
                index += 2
            } else if candType != "relay" {
                return nil
            }
        }

        let remaining = tokens.count - index
        guard remaining.isMultiple(of: 2) else { return nil }
        var usernameFragment: String?
        while index < tokens.count {
            guard tokens[index].allSatisfy(isTokenChar),
                tokens[index + 1].allSatisfy(isByteStringChar)
            else { return nil }
            if tokens[index].lowercased() == "ufrag" {
                let value = tokens[index + 1]
                guard isICEUsernameFragment(value) else { return nil }
                usernameFragment = String(value)
            }
            index += 2
        }

        return ParsedICECandidate(
            foundation: String(foundation),
            component: component,
            protocolName: protocolName,
            priority: priority,
            address: String(address),
            port: port,
            type: candType,
            relatedAddress: relatedAddress,
            relatedPort: relatedPort,
            tcpType: tcpType,
            usernameFragment: usernameFragment
        )
    }

    private static func isICEChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii)
            || (0x61...0x7A).contains(ascii) || ascii == 0x2B || ascii == 0x2F
    }

    private static func isICEUsernameFragment(_ token: Substring) -> Bool {
        (4...256).contains(token.utf8.count) && token.allSatisfy(isICEChar)
    }

    private static func isTokenChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        if (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii) || (0x61...0x7A).contains(ascii) {
            return true
        }
        return "!#$%&'*+-.^_`|~".utf8.contains(ascii)
    }

    private static func isConnectionAddress(_ token: Substring) -> Bool {
        !token.isEmpty
            && token.allSatisfy { character in
                guard let ascii = character.asciiValue else { return false }
                return (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii)
                    || (0x61...0x7A).contains(ascii) || ascii == 0x2E || ascii == 0x3A || ascii == 0x2D
            }
    }

    private static func isByteStringChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return ascii != 0x00 && ascii != 0x0A && ascii != 0x0D && ascii != 0x20
    }

    private static func parseDigits(_ token: Substring, maxDigits: Int, range: ClosedRange<Int>) -> Int? {
        guard !token.isEmpty, token.count <= maxDigits else { return nil }
        var value = 0
        for byte in token.utf8 {
            guard (0x30...0x39).contains(byte) else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return range.contains(value) ? value : nil
    }
}

final class ScriptRTCIceCandidate {
    let candidate: String
    let sdpMid: String?
    let sdpMLineIndex: Int?
    let usernameFragment: String?
    let relayProtocol: String?
    let url: String?
    let parsed: ParsedICECandidate?

    init(
        candidate: String,
        sdpMid: String?,
        sdpMLineIndex: Int?,
        usernameFragment: String?,
        relayProtocol: String?,
        url: String?
    ) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
        self.relayProtocol = relayProtocol
        self.url = url
        let parsed = candidate.isEmpty ? nil : ParsedICECandidate.parse(candidate)
        self.parsed = parsed
        self.usernameFragment = usernameFragment
    }
}

/// Retains legacy WebRTC callback arguments inside a promise reaction so the
/// cycle collector can trace them without strong captures in host closures.
private final class LegacyCallbackHolder: JSReferenceHolder {
    var success: JSValue
    var failure: JSValue
    var resultPromise: JSHostPromise?

    init(success: JSValue, failure: JSValue, resultPromise: JSHostPromise) {
        self.success = success
        self.failure = failure
        self.resultPromise = resultPromise
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(success)
        graph.visit(failure)
        graph.visit(resultPromise)
    }

    func releaseReferences() {
        success = .undefined
        failure = .undefined
        resultPromise = nil
    }
}

/// Standards-compliant WebRTC 1.0 interfaces exposed in Window realms.
/// Provides signaling, configuration, data-channel, stats, and ICE-gathering
/// state machines without opening network sockets.
enum ScriptWebRTC {
    private static let sdpTypes: Set<String> = ["offer", "pranswer", "answer", "rollback"]
    private static let iceTransportPolicies: Set<String> = ["relay", "all"]
    private static let bundlePolicies: Set<String> = ["balanced", "max-compat", "max-bundle"]
    private static let rtcpMuxPolicies: Set<String> = ["require"]

    private static func dictionary(_ value: JSValue, name: String) throws -> JSValue? {
        switch value {
        case .undefined, .null: return nil
        case .object: return value
        default: throw JSError.type("Expected an \(name) dictionary")
        }
    }

    private static func stringMember(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext,
        default fallback: String = ""
    ) throws -> String {
        guard let dictionary else { return fallback }
        switch try context.property(key, of: dictionary) {
        case .undefined: return fallback
        case let value: return try context.string(value)
        }
    }

    private static func optionalStringMember(_ key: String, in dictionary: JSValue?, context: JSContext)
        throws -> String?
    {
        guard let dictionary else { return nil }
        switch try context.property(key, of: dictionary) {
        case .undefined, .null: return nil
        case let value: return try context.string(value)
        }
    }

    private static func optionalNonNullStringMember(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext
    ) throws -> String? {
        guard let dictionary else { return nil }
        switch try context.property(key, of: dictionary) {
        case .undefined: return nil
        case let value: return try context.string(value)
        }
    }

    private static func booleanMember(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext,
        default fallback: Bool
    ) throws -> Bool {
        guard let dictionary else { return fallback }
        switch try context.property(key, of: dictionary) {
        case .undefined: return fallback
        case let value: return value.isTruthy
        }
    }

    private static func optionalBooleanMember(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext
    ) throws -> Bool? {
        guard let dictionary else { return nil }
        switch try context.property(key, of: dictionary) {
        case .undefined: return nil
        case let value: return value.isTruthy
        }
    }

    private static func unsignedShort(_ value: JSValue, in context: JSContext) throws -> Int {
        let number = try context.number(value)
        guard number.isFinite else { return 0 }
        let truncated = number.rounded(.towardZero)
        let residue = truncated.truncatingRemainder(dividingBy: 65536)
        return Int(residue < 0 ? residue + 65536 : residue)
    }

    private static func enforceRangeInteger(
        _ value: JSValue,
        range: ClosedRange<Int>,
        name: String,
        in context: JSContext
    ) throws -> Int {
        let number = try context.number(value)
        guard number.isFinite else { throw JSError.type("Invalid \(name)") }
        let truncated = number.rounded(.towardZero)
        guard truncated >= Double(range.lowerBound), truncated <= Double(range.upperBound) else {
            throw JSError.type("\(name) is out of range")
        }
        return Int(truncated)
    }

    private static func unsignedLong(_ value: JSValue, in context: JSContext) throws -> UInt32 {
        let number = try context.number(value)
        guard number.isFinite, number != 0 else { return 0 }
        let truncated = number.rounded(.towardZero)
        let modulus = 4_294_967_296.0
        let residue = truncated.truncatingRemainder(dividingBy: modulus)
        return UInt32(residue < 0 ? residue + modulus : residue)
    }

    private static func optionalUnsignedShort(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext
    ) throws -> Int? {
        guard let dictionary else { return nil }
        switch try context.property(key, of: dictionary) {
        case .undefined, .null: return nil
        case let value: return try unsignedShort(value, in: context)
        }
    }

    private static func optionalEnforceRangeUnsignedShort(
        _ key: String,
        in dictionary: JSValue?,
        context: JSContext
    ) throws -> Int? {
        guard let dictionary else { return nil }
        switch try context.property(key, of: dictionary) {
        case .undefined: return nil
        case let value:
            return try enforceRangeInteger(value, range: 0...65535, name: key, in: context)
        }
    }

    private static func require<T: AnyObject>(_ value: JSValue, expected: String) throws -> T {
        let (_, state): (JSObject, T) = try requireObject(value, expected: expected)
        return state
    }

    private static func requireObject<T: AnyObject>(
        _ value: JSValue,
        expected: String
    ) throws -> (JSObject, T) {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Expected an \(expected)")
        }
        return (object, state)
    }

    private static func isCallable(_ value: JSValue?) -> Bool {
        value?.isCallable == true
    }

    private static func parseConfiguration(
        _ value: JSValue,
        in context: JSContext
    ) throws -> (
        configuration: ScriptRTCConfiguration,
        certificates: [JSObject],
        certificatesProvided: Bool
    ) {
        let dict = try dictionary(value, name: "RTCConfiguration")
        var configuration = ScriptRTCConfiguration()
        var certificates: [JSObject] = []
        var certificatesProvided = false

        guard let dict else { return (configuration, certificates, false) }

        if let transport = try optionalNonNullStringMember("iceTransportPolicy", in: dict, context: context) {
            guard iceTransportPolicies.contains(transport) else {
                throw JSError.type("Invalid RTCIceTransportPolicy '\(transport)'")
            }
            configuration.iceTransportPolicy = transport
        }

        if let bundle = try optionalNonNullStringMember("bundlePolicy", in: dict, context: context) {
            guard bundlePolicies.contains(bundle) else {
                throw JSError.type("Invalid RTCBundlePolicy '\(bundle)'")
            }
            configuration.bundlePolicy = bundle
        }

        if let mux = try optionalNonNullStringMember("rtcpMuxPolicy", in: dict, context: context) {
            guard rtcpMuxPolicies.contains(mux) else {
                throw JSError.type("Invalid RTCRtcpMuxPolicy '\(mux)'")
            }
            configuration.rtcpMuxPolicy = mux
        }

        let poolValue = try context.property("iceCandidatePoolSize", of: dict)
        if case .undefined = poolValue {
            // Default 0.
        } else {
            configuration.iceCandidatePoolSize = try enforceRangeInteger(
                poolValue,
                range: 0...255,
                name: "iceCandidatePoolSize",
                in: context
            )
        }

        let iceServersValue = try context.property("iceServers", of: dict)
        if case .undefined = iceServersValue {
            // Default [].
        } else {
            var servers: [ScriptRTCIceServer] = []
            let iterable = try context.forEachIterable(iceServersValue) { entry in
                guard case .object = entry else {
                    throw JSError.type("Expected an RTCIceServer dictionary")
                }
                let urlsValue = try context.property("urls", of: entry)
                if case .undefined = urlsValue {
                    throw JSError.type("RTCIceServer.urls is required")
                }
                var urls: [String] = []
                if case .string = urlsValue {
                    urls.append(try context.string(urlsValue))
                } else {
                    let isSequence = try context.forEachIterable(urlsValue) { item in
                        urls.append(try context.string(item))
                    }
                    if !isSequence {
                        urls.append(try context.string(urlsValue))
                    }
                }
                let username = try optionalNonNullStringMember("username", in: entry, context: context)
                let credential = try optionalNonNullStringMember("credential", in: entry, context: context)
                for url in urls {
                    let scheme = try ScriptRTCIceURLValidator.validate(url)
                    if scheme.requiresCredentials {
                        guard username != nil, credential != nil else {
                            throw JSHostException(
                                "InvalidAccessError",
                                "TURN ICE server requires username and credential"
                            )
                        }
                    }
                }
                servers.append(ScriptRTCIceServer(urls: urls, username: username, credential: credential))
            }
            guard iterable else {
                throw JSError.type("RTCConfiguration.iceServers must be iterable")
            }
            configuration.iceServers = servers
        }

        let certsValue = try context.property("certificates", of: dict)
        if case .undefined = certsValue {
            // Default [].
        } else {
            certificatesProvided = true
            let nowMs = Date().timeIntervalSince1970 * 1000.0
            let iterable = try context.forEachIterable(certsValue) { entry in
                let (certObject, cert): (JSObject, ScriptRTCCertificate) = try requireObject(
                    entry,
                    expected: "RTCCertificate"
                )
                guard cert.expires > nowMs else {
                    throw JSHostException("InvalidAccessError", "RTCCertificate has expired")
                }
                certificates.append(certObject)
            }
            guard iterable else {
                throw JSError.type("RTCConfiguration.certificates must be iterable")
            }
        }

        return (configuration, certificates, certificatesProvided)
    }

    private static func configurationObject(
        for connection: ScriptRTCPeerConnection,
        in context: JSContext
    ) throws -> JSValue {
        let config = connection.configuration
        let object = try context.makeObject()
        let servers = try config.iceServers.map { server -> JSValue in
            let entry = try context.makeObject()
            entry["urls"] = try context.makeArray(server.urls.map(JSValue.string))
            if let username = server.username { entry["username"] = .string(username) }
            if let credential = server.credential { entry["credential"] = .string(credential) }
            return .object(entry)
        }
        object["iceServers"] = try context.makeArray(servers)
        object["iceTransportPolicy"] = .string(config.iceTransportPolicy)
        object["bundlePolicy"] = .string(config.bundlePolicy)
        object["rtcpMuxPolicy"] = .string(config.rtcpMuxPolicy)
        object["iceCandidatePoolSize"] = .number(Double(config.iceCandidatePoolSize))
        object["certificates"] = try context.makeArray(connection.certificateObjects.map(JSValue.object))
        return .object(object)
    }

    private static func promiseResult(
        in context: JSContext?,
        _ body: (JSContext, JSHostPromise) throws -> Void
    ) throws -> JSValue {
        guard let context else { throw JSError.host("Context closed") }
        let promise = try context.makePromise()
        do {
            try body(context, promise)
        } catch {
            try context.reject(promise, because: error)
        }
        return promise.value
    }

    /// Bridges a settled promise onto WebRTC 1.0 legacy `(successCallback, failureCallback)` arguments.
    private static func attachLegacyCallbacks(
        to innerPromise: JSHostPromise,
        success: JSValue,
        failure: JSValue,
        passValue: Bool,
        in context: JSContext,
        events: EventInterfaces
    ) throws -> JSValue {
        let outer = try context.makePromise()
        let holder = LegacyCallbackHolder(success: success, failure: failure, resultPromise: outer)
        try context.observeNativePromise(innerPromise.value, retaining: holder) {
            [weak context, weak events, weak holder] outcome in
            guard let context, let events, let holder else { return }
            let successValue = holder.success
            let failureValue = holder.failure
            let outerPromise = holder.resultPromise
            holder.releaseReferences()
            switch outcome {
            case .success(let value):
                if successValue.isCallable {
                    let callback = try context.callback(from: successValue)
                    try events.invoke(callback, arguments: passValue ? [value] : [])
                }
            case .failure(let error):
                if failureValue.isCallable {
                    let reason = try context.rejectionValue(for: error)
                    let callback = try context.callback(from: failureValue)
                    try events.invoke(callback, arguments: [reason])
                }
            }
            if let outerPromise { try context.resolve(outerPromise, with: .undefined) }
        }
        return outer.value
    }

    private enum LegacyOverloadStyle {
        /// `(successCb, failureCb, options?)` vs `(options?)`, forwarding resolved value to `successCb`.
        case leadingCallbacks(methodName: String)
        /// `(input, successCb, failureCb?)` vs `(input?)`, invoking `successCb()` with no arguments.
        case trailingCallbacks
    }

    /// Runs a WebRTC promise-returning operation that also supports the WebRTC 1.0
    /// legacy `(successCallback, failureCallback)` overload.
    private static func promiseOrLegacyResult(
        arguments: [JSValue],
        style: LegacyOverloadStyle,
        in context: JSContext,
        events: EventInterfaces,
        _ body: (_ isLegacy: Bool) throws -> JSValue
    ) throws -> JSValue {
        let callbacks: (success: JSValue, failure: JSValue, passValue: Bool)?
        switch style {
        case .leadingCallbacks(let methodName):
            if isCallable(arguments.first) {
                guard arguments.count >= 2, isCallable(arguments[1]) else {
                    return try promiseResult(in: context) { _, _ in
                        throw JSError.type(
                            "\(methodName) legacy overload requires success and failure callbacks"
                        )
                    }
                }
                callbacks = (arguments[0], arguments[1], true)
            } else {
                callbacks = nil
            }
        case .trailingCallbacks:
            if arguments.count >= 2, isCallable(arguments[1]) {
                callbacks = (arguments[1], arguments.dropFirst(2).first ?? .undefined, false)
            } else {
                callbacks = nil
            }
        }

        let inner = try context.makePromise()
        do {
            let value = try body(callbacks != nil)
            try context.resolve(inner, with: value)
        } catch {
            try context.reject(inner, because: error)
        }
        if let callbacks {
            return try attachLegacyCallbacks(
                to: inner,
                success: callbacks.success,
                failure: callbacks.failure,
                passValue: callbacks.passValue,
                in: context,
                events: events
            )
        }
        return inner.value
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        bridge: ScriptBridge? = nil,
        connections: ScriptRTCConnections,
        blobPrototype: JSObject
    ) {
        let sessionPrototype = installSessionDescription(in: context)
        let iceCandidatePrototype = installIceCandidate(in: context)
        let iceEvent = installIceEvent(in: context, events: events)
        let iceErrorEvent = installIceErrorEvent(in: context, events: events)
        let dataChannelPrototype = installDataChannel(in: context, events: events)
        let transportPrototypes = ScriptRTCTransportBindings.install(
            in: context,
            events: events,
            candidatePrototype: iceCandidatePrototype
        )
        let sctpTransportPrototype = installSCTPTransport(in: context, events: events)
        let dataChannelEvent = installDataChannelEvent(in: context, events: events)
        let trackEvent = installTrackEvent(in: context, events: events)
        let rtpPrototypes = ScriptRTCRtpBindings.install(
            in: context,
            events: events,
            timers: timers,
            validateTrack: { value in
                let (object, track) = try ScriptMediaTrack.require(value)
                return (object, track.kind.rawValue)
            },
            validateStream: { try ScriptMediaStream.require($0).0 },
            makeRemoteTrack: { kind in
                guard let kind = ScriptMediaTrack.Kind(rawValue: kind) else { return nil }
                if let bridge { return try ScriptMedia.makeRemoteTrack(kind: kind, in: bridge) }
                return try ScriptMedia.makeRemoteTrack(kind: kind, in: context, events: events)
            }
        )
        let statsReportPrototype = installStatsReport(in: context)
        let certificatePrototype = installCertificate(in: context)
        let rtcErrorPrototype = installRTCError(in: context)
        installRTCErrorEvent(in: context, events: events, rtcErrorPrototype: rtcErrorPrototype)
        installPeerConnection(
            in: context,
            events: events,
            timers: timers,
            sessionPrototype: sessionPrototype,
            dataChannelPrototype: dataChannelPrototype,
            sctpTransportPrototype: sctpTransportPrototype,
            transportPrototypes: transportPrototypes,
            statsReportPrototype: statsReportPrototype,
            certificatePrototype: certificatePrototype,
            bridge: bridge,
            connections: connections,
            rtpPrototypes: rtpPrototypes,
            trackEvent: trackEvent
        )
        connections.configure(
            .init(
                dataChannelPrototype: dataChannelPrototype,
                dataChannelEventPrototype: dataChannelEvent.prototype,
                iceCandidatePrototype: iceCandidatePrototype,
                iceEventPrototype: iceEvent.prototype,
                iceErrorEventPrototype: iceErrorEvent.prototype,
                statsReportPrototype: statsReportPrototype,
                blobPrototype: blobPrototype,
                iceCandidateSlot: iceEvent.candidateSlot,
                dataChannelEventSlot: dataChannelEvent.channelSlot,
                iceURLSlot: iceEvent.urlSlot,
                iceErrorAddressSlot: iceErrorEvent.addressSlot,
                iceErrorPortSlot: iceErrorEvent.portSlot,
                iceErrorURLSlot: iceErrorEvent.urlSlot,
                iceErrorCodeSlot: iceErrorEvent.errorCodeSlot,
                iceErrorTextSlot: iceErrorEvent.errorTextSlot
            )
        )
    }

    private static let rtcErrorDetails: Set<String> = [
        "data-channel-failure",
        "dtls-failure",
        "fingerprint-failure",
        "sctp-failure",
        "sdp-syntax-error",
        "hardware-encoder-not-available",
        "hardware-encoder-error",
    ]

    private static func installRTCError(in context: JSContext) -> JSObject? {
        guard let domException = DOMException.baseType(in: context) else { return nil }
        let rtcError = context.installHostException(
            "RTCError",
            length: 1,
            inheriting: domException,
            attributes: [
                ("errorDetail", { _ in .string("") }),
                ("sdpLineNumber", { _ in .null }),
                ("sctpCauseCode", { _ in .null }),
                ("receivedAlert", { _ in .null }),
                ("sentAlert", { _ in .null }),
            ]
        ) { [weak context] arguments, toString in
            guard let context else { throw JSError.host("Context closed") }
            guard let first = arguments.first, case .object = first else {
                throw JSError.type("RTCErrorInit is required")
            }
            let detailValue = try context.property("errorDetail", of: first)
            if case .undefined = detailValue {
                throw JSError.type("RTCErrorInit.errorDetail is required")
            }
            let detail = try toString(detailValue)
            guard rtcErrorDetails.contains(detail) else {
                throw JSError.type("Invalid RTCErrorDetailType '\(detail)'")
            }
            let message: String
            if let second = arguments.dropFirst().first {
                if case .undefined = second {
                    message = ""
                } else {
                    message = try toString(second)
                }
            } else {
                message = ""
            }
            func optionalInt(_ key: String, unsigned: Bool = false) throws -> JSValue {
                let raw = try context.property(key, of: first)
                if case .undefined = raw { return .null }
                if case .null = raw { return .null }
                let value = try context.int32(raw)
                return .number(Double(unsigned ? Int(UInt32(bitPattern: value)) : Int(value)))
            }
            let values: [String: JSValue] = [
                "errorDetail": .string(detail),
                "sdpLineNumber": try optionalInt("sdpLineNumber"),
                "sctpCauseCode": try optionalInt("sctpCauseCode"),
                "receivedAlert": try optionalInt("receivedAlert", unsigned: true),
                "sentAlert": try optionalInt("sentAlert", unsigned: true),
            ]
            return (JSHostException("OperationError", message), values)
        }
        guard rtcError != nil,
            case .object(let constructor) = context.globalObject["RTCError"],
            case .object(let prototype) = constructor["prototype"]
        else { return nil }
        return prototype
    }

    private static func installRTCErrorEvent(
        in context: JSContext,
        events: EventInterfaces,
        rtcErrorPrototype: JSObject?
    ) {
        let errorSlot = JSHostSlot("rtcErrorEventError")
        let interface = context.installHostInterface(
            "RTCErrorEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("RTCErrorEvent requires type and eventInitDict")
            }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else {
                throw JSError.type("RTCErrorEventInit is required")
            }
            let errorValue = try context.property("error", of: options)
            guard case .object = errorValue,
                let rtcErrorPrototype,
                let objectGlobal = context.globalObject["Object"],
                let getDescriptor = try? context.callback(
                    from: context.property("getOwnPropertyDescriptor", of: objectGlobal)
                ),
                let descriptor = try? context.invoke(
                    getDescriptor,
                    arguments: [.object(rtcErrorPrototype), .string("errorDetail")]
                ),
                let getterValue = try? context.property("get", of: descriptor),
                let getter = try? context.callback(from: getterValue)
            else {
                throw JSError.type("RTCErrorEventInit.error must be an RTCError")
            }
            // Private-slot brand check via RTCError.prototype.errorDetail getter.
            _ = try context.invokeCallback(getter, this: errorValue, arguments: [])
            errorSlot[object] = errorValue
        }
        interface.getter("error") { receiver in
            guard case .object(let object) = receiver, let value = errorSlot[object] else {
                throw JSError.type("Expected an RTCErrorEvent")
            }
            return value
        }
    }

    private static func installSessionDescription(in context: JSContext) -> JSObject {
        let sessionInterface = context.installHostInterface("RTCSessionDescription", length: 1) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Context closed") }
            guard let input = arguments.first, case .object = input else {
                throw JSError.type("RTCSessionDescriptionInit is required")
            }
            let typeValue = try context.property("type", of: input)
            if case .undefined = typeValue {
                throw JSError.type("RTCSessionDescriptionInit.type is required")
            }
            let type = try context.string(typeValue)
            guard sdpTypes.contains(type) else {
                throw JSError.type("Invalid RTCSdpType")
            }
            let sdp = try stringMember("sdp", in: input, context: context)
            object.hostState = ScriptRTCSessionDescription(type: type, sdp: sdp)
        }
        sessionInterface.getter("type") {
            let description: ScriptRTCSessionDescription = try require($0, expected: "RTCSessionDescription")
            return .string(description.type)
        }
        sessionInterface.getter("sdp") {
            let description: ScriptRTCSessionDescription = try require($0, expected: "RTCSessionDescription")
            return .string(description.sdp)
        }
        sessionInterface.method("toJSON", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let description: ScriptRTCSessionDescription = try require(
                receiver,
                expected: "RTCSessionDescription"
            )
            let object = try context.makeObject()
            object["type"] = .string(description.type)
            object["sdp"] = .string(description.sdp)
            return .object(object)
        }
        return sessionInterface.prototype
    }

    private static func installIceCandidate(in context: JSContext) -> JSObject {
        let candidateInterface = context.installHostInterface("RTCIceCandidate", length: 0) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Context closed") }
            let input = try dictionary(arguments.first ?? .undefined, name: "RTCIceCandidateInit")
            let candidate = try stringMember("candidate", in: input, context: context)
            let sdpMid = try optionalStringMember("sdpMid", in: input, context: context)
            let sdpMLineIndex = try optionalUnsignedShort("sdpMLineIndex", in: input, context: context)
            let usernameFragment = try optionalStringMember("usernameFragment", in: input, context: context)
            let relayProtocol = try optionalStringMember("relayProtocol", in: input, context: context)
            let url = try optionalStringMember("url", in: input, context: context)
            guard sdpMid != nil || sdpMLineIndex != nil else {
                throw JSError.type("RTCIceCandidateInit requires sdpMid or sdpMLineIndex")
            }
            object.hostState = ScriptRTCIceCandidate(
                candidate: candidate,
                sdpMid: sdpMid,
                sdpMLineIndex: sdpMLineIndex,
                usernameFragment: usernameFragment,
                relayProtocol: relayProtocol,
                url: url
            )
        }
        candidateInterface.getter("candidate") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return .string(candidate.candidate)
        }
        candidateInterface.getter("sdpMid") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.sdpMid.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("sdpMLineIndex") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.sdpMLineIndex.map { .number(Double($0)) } ?? .null
        }
        candidateInterface.getter("foundation") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .string($0.foundation) } ?? .null
        }
        candidateInterface.getter("component") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed?.component.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("priority") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .number(Double($0.priority)) } ?? .null
        }
        candidateInterface.getter("address") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .string($0.address) } ?? .null
        }
        candidateInterface.getter("protocol") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .string($0.protocolName) } ?? .null
        }
        candidateInterface.getter("port") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .number(Double($0.port)) } ?? .null
        }
        candidateInterface.getter("type") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed.map { .string($0.type) } ?? .null
        }
        candidateInterface.getter("tcpType") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed?.tcpType.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relatedAddress") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed?.relatedAddress.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relatedPort") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.parsed?.relatedPort.map { .number(Double($0)) } ?? .null
        }
        candidateInterface.getter("usernameFragment") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.usernameFragment.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relayProtocol") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.relayProtocol.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("url") {
            let candidate: ScriptRTCIceCandidate = try require($0, expected: "RTCIceCandidate")
            return candidate.url.map(JSValue.string) ?? .null
        }
        candidateInterface.method("toJSON", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let candidate: ScriptRTCIceCandidate = try require(receiver, expected: "RTCIceCandidate")
            let object = try context.makeObject()
            object["candidate"] = .string(candidate.candidate)
            object["sdpMid"] = candidate.sdpMid.map(JSValue.string) ?? .null
            object["sdpMLineIndex"] = candidate.sdpMLineIndex.map { .number(Double($0)) } ?? .null
            object["usernameFragment"] = candidate.usernameFragment.map(JSValue.string) ?? .null
            return .object(object)
        }
        return candidateInterface.prototype
    }

    private static func installIceEvent(
        in context: JSContext,
        events: EventInterfaces
    ) -> (prototype: JSObject, candidateSlot: JSHostSlot, urlSlot: JSHostSlot) {
        let candidateSlot = JSHostSlot("iceCandidate")
        let urlSlot = JSHostSlot("iceCandidateURL")
        let iceEventInterface = context.installHostInterface(
            "RTCPeerConnectionIceEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            let dict = try dictionary(options, name: "RTCPeerConnectionIceEventInit")
            let candidateValue: JSValue
            if let dict {
                switch try context.property("candidate", of: dict) {
                case .undefined, .null:
                    candidateValue = .null
                case let value:
                    _ = try require(value, expected: "RTCIceCandidate") as ScriptRTCIceCandidate
                    candidateValue = value
                }
            } else {
                candidateValue = .null
            }
            let url = try optionalStringMember("url", in: dict, context: context)
            candidateSlot[object] = candidateValue
            urlSlot[object] = url.map(JSValue.string) ?? .null
        }
        iceEventInterface.getter("candidate") { receiver in
            guard case .object(let object) = receiver, let value = candidateSlot[object] else {
                throw JSError.type("Expected an RTCPeerConnectionIceEvent")
            }
            return value
        }
        iceEventInterface.getter("url") { receiver in
            guard case .object(let object) = receiver, let value = urlSlot[object] else {
                throw JSError.type("Expected an RTCPeerConnectionIceEvent")
            }
            return value
        }
        return (iceEventInterface.prototype, candidateSlot, urlSlot)
    }

    private static func installIceErrorEvent(
        in context: JSContext,
        events: EventInterfaces
    ) -> (
        prototype: JSObject,
        addressSlot: JSHostSlot,
        portSlot: JSHostSlot,
        urlSlot: JSHostSlot,
        errorCodeSlot: JSHostSlot,
        errorTextSlot: JSHostSlot
    ) {
        let addressSlot = JSHostSlot("iceErrorAddress")
        let portSlot = JSHostSlot("iceErrorPort")
        let urlSlot = JSHostSlot("iceErrorURL")
        let errorCodeSlot = JSHostSlot("iceErrorCode")
        let errorTextSlot = JSHostSlot("iceErrorText")

        let interface = context.installHostInterface(
            "RTCPeerConnectionIceErrorEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("RTCPeerConnectionIceErrorEvent requires type and eventInitDict")
            }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard let dict = try dictionary(options, name: "RTCPeerConnectionIceErrorEventInit") else {
                throw JSError.type("RTCPeerConnectionIceErrorEventInit is required")
            }
            let codeValue = try context.property("errorCode", of: dict)
            if case .undefined = codeValue {
                throw JSError.type("RTCPeerConnectionIceErrorEventInit.errorCode is required")
            }
            let errorCode = try unsignedShort(codeValue, in: context)
            let address = try optionalStringMember("address", in: dict, context: context)
            let port = try optionalUnsignedShort("port", in: dict, context: context)
            let url = try stringMember("url", in: dict, context: context)
            let errorText = try stringMember("errorText", in: dict, context: context)
            addressSlot[object] = address.map(JSValue.string) ?? .null
            portSlot[object] = port.map { .number(Double($0)) } ?? .null
            urlSlot[object] = .string(url)
            errorCodeSlot[object] = .number(Double(errorCode))
            errorTextSlot[object] = .string(errorText)
        }
        for (name, slot) in [
            ("address", addressSlot), ("port", portSlot), ("url", urlSlot),
            ("errorCode", errorCodeSlot), ("errorText", errorTextSlot),
        ] {
            interface.getter(name) { receiver in
                guard case .object(let object) = receiver, let value = slot[object] else {
                    throw JSError.type("Expected an RTCPeerConnectionIceErrorEvent")
                }
                return value
            }
        }
        return (
            interface.prototype,
            addressSlot,
            portSlot,
            urlSlot,
            errorCodeSlot,
            errorTextSlot
        )
    }

    private static func installDataChannel(in context: JSContext, events: EventInterfaces) -> JSObject {
        context.installHostInterface("RTCDataChannel", inheriting: events.targetPrototype) { interface in
            interface.getter("label") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .string(channel.label)
            }
            interface.getter("ordered") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .boolean(channel.ordered)
            }
            interface.getter("maxPacketLifeTime") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return channel.maxPacketLifeTime.map { .number(Double($0)) } ?? .null
            }
            interface.getter("maxRetransmits") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return channel.maxRetransmits.map { .number(Double($0)) } ?? .null
            }
            interface.getter("protocol") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .string(channel.protocolName)
            }
            interface.getter("negotiated") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .boolean(channel.negotiated)
            }
            interface.getter("id") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return channel.id.map { .number(Double($0)) } ?? .null
            }
            interface.getter("readyState") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .string(channel.readyState.rawValue)
            }
            interface.getter("bufferedAmount") {
                let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                return .number(channel.bufferedAmount)
            }
            interface.accessor(
                "bufferedAmountLowThreshold",
                get: {
                    let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                    return .number(Double(channel.bufferedAmountLowThreshold))
                },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                    channel.bufferedAmountLowThreshold = try unsignedLong(value, in: context)
                }
            )
            interface.accessor(
                "binaryType",
                get: {
                    let channel: ScriptRTCDataChannel = try require($0, expected: "RTCDataChannel")
                    return .string(channel.binaryType)
                },
                set: { [weak context] receiver, value in
                    let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                    if let type = try context?.string(value), type == "blob" || type == "arraybuffer" {
                        channel.binaryType = type
                    }
                }
            )
            for type in ["open", "closing", "close", "message", "error", "bufferedamountlow"] {
                interface.accessor(
                    "on" + type,
                    get: { receiver in
                        let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                        return channel.listeners.handler(type, on: channel.target)
                    },
                    set: { receiver, value in
                        let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                        channel.listeners.setHandler(type, on: channel.target, to: value)
                    }
                )
            }
            interface.method("close", length: 0) { receiver, _ in
                let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                channel.closeFromScript()
                return .undefined
            }
            interface.method("send", length: 1) { [weak context] receiver, arguments in
                guard let context else { throw JSError.host("Context closed") }
                let channel: ScriptRTCDataChannel = try require(receiver, expected: "RTCDataChannel")
                try channel.send(arguments, in: context)
                return .undefined
            }
        }
    }

    private static func installSCTPTransport(in context: JSContext, events: EventInterfaces) -> JSObject {
        context.installHostInterface("RTCSctpTransport", inheriting: events.targetPrototype) { interface in
            interface.getter("transport") {
                let transport: ScriptRTCSCTPTransport = try require($0, expected: "RTCSctpTransport")
                return transport.dtlsTransportObject.map { .object($0) } ?? .null
            }
            interface.getter("state") {
                let transport: ScriptRTCSCTPTransport = try require($0, expected: "RTCSctpTransport")
                return .string(transport.state.rawValue)
            }
            interface.getter("maxMessageSize") {
                let transport: ScriptRTCSCTPTransport = try require($0, expected: "RTCSctpTransport")
                return .number(transport.maxMessageSize)
            }
            interface.getter("maxChannels") {
                let transport: ScriptRTCSCTPTransport = try require($0, expected: "RTCSctpTransport")
                return transport.maxChannels.map { .number(Double($0)) } ?? .null
            }
            interface.accessor(
                "onstatechange",
                get: { receiver in
                    let transport: ScriptRTCSCTPTransport = try require(
                        receiver,
                        expected: "RTCSctpTransport"
                    )
                    return transport.listeners.handler("statechange", on: transport.target)
                },
                set: { receiver, value in
                    let transport: ScriptRTCSCTPTransport = try require(
                        receiver,
                        expected: "RTCSctpTransport"
                    )
                    transport.listeners.setHandler("statechange", on: transport.target, to: value)
                }
            )
        }
    }

    private static func installTrackEvent(
        in context: JSContext,
        events: EventInterfaces
    ) -> ScriptRTCTrackEventArtifacts {
        let receiverSlot = JSHostSlot("rtcTrackEventReceiver")
        let trackSlot = JSHostSlot("rtcTrackEventTrack")
        let streamsSlot = JSHostSlot("rtcTrackEventStreams")
        let transceiverSlot = JSHostSlot("rtcTrackEventTransceiver")
        let interface = context.installHostInterface(
            "RTCTrackEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("RTCTrackEvent requires type and eventInitDict")
            }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard let dictionary = try dictionary(options, name: "RTCTrackEventInit") else {
                throw JSError.type("RTCTrackEventInit is required")
            }
            let receiver = try context.property("receiver", of: dictionary)
            let track = try context.property("track", of: dictionary)
            let transceiver = try context.property("transceiver", of: dictionary)
            _ = try require(receiver, expected: "RTCRtpReceiver") as ScriptRTCRtpReceiver
            _ = try require(track, expected: "MediaStreamTrack") as ScriptMediaTrack
            _ = try require(transceiver, expected: "RTCRtpTransceiver") as ScriptRTCRtpTransceiver
            let streams = try context.property("streams", of: dictionary)
            let streamValues: [JSValue]
            if case .undefined = streams {
                streamValues = []
            } else {
                streamValues = try context.iterate(streams)
                for stream in streamValues {
                    _ = try require(stream, expected: "MediaStream") as ScriptMediaStream
                }
            }
            receiverSlot[object] = receiver
            trackSlot[object] = track
            streamsSlot[object] = try context.makeArray(streamValues)
            transceiverSlot[object] = transceiver
        }
        for (name, slot) in [
            ("receiver", receiverSlot),
            ("track", trackSlot),
            ("streams", streamsSlot),
            ("transceiver", transceiverSlot),
        ] {
            interface.getter(name) { receiver in
                guard case .object(let object) = receiver, let value = slot[object] else {
                    throw JSError.type("Expected an RTCTrackEvent")
                }
                return value
            }
        }
        return .init(
            prototype: interface.prototype,
            receiverSlot: receiverSlot,
            trackSlot: trackSlot,
            streamsSlot: streamsSlot,
            transceiverSlot: transceiverSlot
        )
    }

    private static func installDataChannelEvent(
        in context: JSContext,
        events: EventInterfaces
    ) -> (prototype: JSObject, channelSlot: JSHostSlot) {
        let channelSlot = JSHostSlot("rtcDataChannel")
        let interface = context.installHostInterface(
            "RTCDataChannelEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("RTCDataChannelEvent requires type and eventInitDict")
            }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard let dict = try dictionary(options, name: "RTCDataChannelEventInit") else {
                throw JSError.type("RTCDataChannelEventInit is required")
            }
            let channelValue = try context.property("channel", of: dict)
            _ = try require(channelValue, expected: "RTCDataChannel") as ScriptRTCDataChannel
            channelSlot[object] = channelValue
        }
        interface.getter("channel") { receiver in
            guard case .object(let object) = receiver, let value = channelSlot[object] else {
                throw JSError.type("Expected an RTCDataChannelEvent")
            }
            return value
        }
        return (interface.prototype, channelSlot)
    }

    private static func installStatsReport(in context: JSContext) -> JSObject {
        context.installHostInterface("RTCStatsReport") { interface in
            interface.getter("size") {
                let report: ScriptRTCStatsReport = try require($0, expected: "RTCStatsReport")
                return .number(Double(report.entries.count))
            }
            interface.method("get", length: 1) { [weak context] receiver, arguments in
                guard let context else { throw JSError.host("Context closed") }
                let report: ScriptRTCStatsReport = try require(receiver, expected: "RTCStatsReport")
                guard let first = arguments.first else { throw JSError.type("Missing stats key") }
                let key = try context.string(first)
                return report.value(for: key) ?? .undefined
            }
            interface.method("has", length: 1) { [weak context] receiver, arguments in
                guard let context else { throw JSError.host("Context closed") }
                let report: ScriptRTCStatsReport = try require(receiver, expected: "RTCStatsReport")
                guard let first = arguments.first else { throw JSError.type("Missing stats key") }
                let key = try context.string(first)
                return .boolean(report.value(for: key) != nil)
            }
            context.installPairIteration(
                "RTCStatsReport",
                on: interface,
                require: { try require($0, expected: "RTCStatsReport") as ScriptRTCStatsReport }
            ) {
                report,
                index in
                guard index < report.entries.count else { return nil }
                let entry = report.entries[index]
                return (entry.key, entry.value)
            }
        }
    }

    private static func installCertificate(in context: JSContext) -> JSObject {
        context.installHostInterface("RTCCertificate") { interface in
            interface.getter("expires") {
                let cert: ScriptRTCCertificate = try require($0, expected: "RTCCertificate")
                return .number(cert.expires)
            }
            interface.method("getFingerprints", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let cert: ScriptRTCCertificate = try require(receiver, expected: "RTCCertificate")
                let entry = try context.makeObject()
                entry["algorithm"] = .string(cert.fingerprintAlgorithm)
                entry["value"] = .string(cert.fingerprintValue)
                return try context.makeArray([.object(entry)])
            }
        }
    }

    private static func installPeerConnection(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        sessionPrototype: JSObject,
        dataChannelPrototype: JSObject,
        sctpTransportPrototype: JSObject,
        transportPrototypes: ScriptRTCTransportPrototypes,
        statsReportPrototype: JSObject,
        certificatePrototype: JSObject,
        bridge: ScriptBridge?,
        connections: ScriptRTCConnections,
        rtpPrototypes: ScriptRTCRtpBindings.Prototypes,
        trackEvent: ScriptRTCTrackEventArtifacts
    ) {
        let interface = context.installHostInterface(
            "RTCPeerConnection",
            length: 0,
            inheriting: events.targetPrototype
        ) { [weak context, weak events, weak timers, weak bridge, weak connections] object, arguments in
            guard let context, let events, let timers, let connections else {
                throw JSError.host("Context closed")
            }
            let parsed = try parseConfiguration(arguments.first ?? .undefined, in: context)
            let connection = try ScriptRTCPeerConnection(
                configuration: parsed.configuration,
                certificates: parsed.certificates,
                events: events,
                timers: timers,
                bridge: bridge,
                connections: connections,
                rtpPrototypes: rtpPrototypes,
                trackEvent: trackEvent,
                sctpTransportPrototype: sctpTransportPrototype,
                transportPrototypes: transportPrototypes
            )
            connection.wrapperObject = object
            object.hostState = connection
            connections.register(connection, on: object)
        }

        // Static RTCPeerConnection.generateCertificate(keygenAlgorithm)
        if case .object(let constructor) = interface.prototype["constructor"] {
            constructor["generateCertificate"] = .object(
                context.makeHostFunction("generateCertificate", length: 1) {
                    [weak context, weak certificatePrototype] arguments in
                    try promiseResult(in: context) { context, promise in
                        guard let certificatePrototype else { throw JSError.host("Context closed") }
                        guard let algorithm = arguments.first else {
                            throw JSError.type("keygenAlgorithm is required")
                        }
                        if case .undefined = algorithm {
                            throw JSError.type("keygenAlgorithm is required")
                        }
                        let algorithmName: String
                        var requestedExpiresMs: Double = 30 * 86_400_000.0
                        if case .string = algorithm {
                            algorithmName = try context.string(algorithm).uppercased()
                        } else if case .object = algorithm {
                            let nameValue = try context.property("name", of: algorithm)
                            if case .undefined = nameValue {
                                throw JSError.type("keygenAlgorithm.name is required")
                            }
                            algorithmName = try context.string(nameValue).uppercased()
                            let expiresValue = try context.property("expires", of: algorithm)
                            if case .undefined = expiresValue {
                                // Default 30 days.
                            } else {
                                let duration = try context.number(expiresValue)
                                guard duration.isFinite, duration >= 0 else {
                                    throw JSError.type("Invalid certificate expires value")
                                }
                                requestedExpiresMs = duration
                            }
                        } else {
                            throw JSError.type("Invalid keygenAlgorithm")
                        }
                        // The native identity implementation currently creates
                        // only P-256 ECDSA certificates. Do not claim an RSA
                        // algorithm while returning a different key type.
                        guard algorithmName == "ECDSA" else {
                            throw JSHostException(
                                "NotSupportedError",
                                "Unsupported certificate keygenAlgorithm"
                            )
                        }
                        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: requestedExpiresMs / 1000)
                        let certObject = context.makeHostObject(prototype: certificatePrototype)
                        certObject.hostState = ScriptRTCCertificate(identity: identity)
                        try context.resolve(promise, with: .object(certObject))
                    }
                }
            )
        }

        // Session description getters
        interface.getter("localDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.localDescription.map { .object($0.object) } ?? .null
        }
        interface.getter("currentLocalDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.currentLocalDescription.map { .object($0.object) } ?? .null
        }
        interface.getter("pendingLocalDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.pendingLocalDescription.map { .object($0.object) } ?? .null
        }
        interface.getter("remoteDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.remoteDescription.map { .object($0.object) } ?? .null
        }
        interface.getter("currentRemoteDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.currentRemoteDescription.map { .object($0.object) } ?? .null
        }
        interface.getter("pendingRemoteDescription") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.pendingRemoteDescription.map { .object($0.object) } ?? .null
        }

        // State getters
        interface.getter("signalingState") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return .string(connection.signalingState.rawValue)
        }
        interface.getter("iceGatheringState") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return .string(connection.iceGatheringState.rawValue)
        }
        interface.getter("iceConnectionState") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return .string(connection.iceConnectionState.rawValue)
        }
        interface.getter("connectionState") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return .string(connection.connectionState.rawValue)
        }
        interface.getter("canTrickleIceCandidates") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.canTrickleIceCandidates.map(JSValue.boolean) ?? .null
        }
        interface.getter("sctp") {
            let connection: ScriptRTCPeerConnection = try require($0, expected: "RTCPeerConnection")
            return connection.sctpTransport.map { .object($0.object) } ?? .null
        }

        // Event handler IDL attributes
        for type in [
            "icecandidate", "icegatheringstatechange", "signalingstatechange",
            "iceconnectionstatechange", "connectionstatechange", "datachannel",
            "negotiationneeded", "icecandidateerror", "track",
        ] {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let connection: ScriptRTCPeerConnection = try require(
                        receiver,
                        expected: "RTCPeerConnection"
                    )
                    return connection.listeners.handler(type, on: connection.target)
                },
                set: { receiver, value in
                    let connection: ScriptRTCPeerConnection = try require(
                        receiver,
                        expected: "RTCPeerConnection"
                    )
                    connection.listeners.setHandler(type, on: connection.target, to: value)
                }
            )
        }

        // createDataChannel(label, dataChannelDict?)
        interface.method("createDataChannel", length: 1) {
            [weak context, weak events, weak dataChannelPrototype] receiver, arguments in
            guard let context, let events, let dataChannelPrototype else {
                throw JSError.host("Context closed")
            }
            let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                receiver,
                expected: "RTCPeerConnection"
            )
            guard let labelArg = arguments.first else {
                throw JSError.type("createDataChannel requires a label")
            }
            let label = try context.string(labelArg)
            guard label.utf8.count <= 65535 else {
                throw JSError.type("RTCDataChannel label exceeds 65535 UTF-8 bytes")
            }
            let dict = try dictionary(arguments.dropFirst().first ?? .undefined, name: "RTCDataChannelInit")
            let ordered = try booleanMember("ordered", in: dict, context: context, default: true)
            let maxPacketLifeTime = try optionalEnforceRangeUnsignedShort(
                "maxPacketLifeTime",
                in: dict,
                context: context
            )
            let maxRetransmits = try optionalEnforceRangeUnsignedShort(
                "maxRetransmits",
                in: dict,
                context: context
            )
            if maxPacketLifeTime != nil, maxRetransmits != nil {
                throw JSError.type("Cannot specify both maxPacketLifeTime and maxRetransmits")
            }
            let protocolName = try stringMember("protocol", in: dict, context: context)
            guard protocolName.utf8.count <= 65535 else {
                throw JSError.type("RTCDataChannel protocol exceeds 65535 UTF-8 bytes")
            }
            let negotiated = try booleanMember("negotiated", in: dict, context: context, default: false)
            let id = try optionalEnforceRangeUnsignedShort("id", in: dict, context: context)
            if negotiated, id == nil {
                throw JSError.type("Negotiated RTCDataChannel requires an id")
            }
            if id == 65535 {
                throw JSError.type("RTCDataChannel id 65535 is invalid")
            }
            let channelObject = try connection.createDataChannel(
                label: label,
                ordered: ordered,
                maxPacketLifeTime: maxPacketLifeTime,
                maxRetransmits: maxRetransmits,
                protocolName: protocolName,
                negotiated: negotiated,
                id: id,
                on: peerObject,
                channelPrototype: dataChannelPrototype,
                context: context,
                events: events
            )
            return .object(channelObject)
        }

        // createOffer(options?) and legacy createOffer(successCb, failureCb, options?)
        interface.method("createOffer", length: 0) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            return try promiseOrLegacyResult(
                arguments: arguments,
                style: .leadingCallbacks(methodName: "createOffer"),
                in: context,
                events: events
            ) { legacy in
                let connection: ScriptRTCPeerConnection = try require(
                    receiver,
                    expected: "RTCPeerConnection"
                )
                let optionsValue =
                    legacy ? (arguments.dropFirst(2).first ?? .undefined) : (arguments.first ?? .undefined)
                let options = try dictionary(optionsValue, name: "RTCOfferOptions")
                let iceRestart = try booleanMember(
                    "iceRestart",
                    in: options,
                    context: context,
                    default: false
                )
                let audio = try optionalBooleanMember(
                    "offerToReceiveAudio",
                    in: options,
                    context: context
                )
                let video = try optionalBooleanMember(
                    "offerToReceiveVideo",
                    in: options,
                    context: context
                )
                let sdp = try connection.createOffer(
                    iceRestart: iceRestart,
                    offerToReceiveAudio: audio,
                    offerToReceiveVideo: video,
                    context: context,
                    events: events
                )
                let result = try context.makeObject()
                result["type"] = .string("offer")
                result["sdp"] = .string(sdp)
                return .object(result)
            }
        }

        // createAnswer(options?) and legacy createAnswer(successCb, failureCb, options?)
        interface.method("createAnswer", length: 0) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            return try promiseOrLegacyResult(
                arguments: arguments,
                style: .leadingCallbacks(methodName: "createAnswer"),
                in: context,
                events: events
            ) { legacy in
                let connection: ScriptRTCPeerConnection = try require(
                    receiver,
                    expected: "RTCPeerConnection"
                )
                let optionsValue =
                    legacy ? (arguments.dropFirst(2).first ?? .undefined) : (arguments.first ?? .undefined)
                _ = try dictionary(optionsValue, name: "RTCAnswerOptions")
                let sdp = try connection.createAnswer()
                let result = try context.makeObject()
                result["type"] = .string("answer")
                result["sdp"] = .string(sdp)
                return .object(result)
            }
        }

        // setLocalDescription(description?) and legacy (description, successCb, failureCb)
        interface.method("setLocalDescription", length: 0) {
            [weak context, weak events, weak sessionPrototype] receiver, arguments in
            guard let context, let events, let sessionPrototype else {
                throw JSError.host("Context closed")
            }
            return try promiseOrLegacyResult(
                arguments: arguments,
                style: .trailingCallbacks,
                in: context,
                events: events
            ) { _ in
                let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                    receiver,
                    expected: "RTCPeerConnection"
                )
                let dict = try dictionary(
                    arguments.first ?? .undefined,
                    name: "RTCLocalSessionDescriptionInit"
                )
                let explicitType: String?
                let explicitSDP: String?
                if let dict {
                    let typeValue = try context.property("type", of: dict)
                    if case .undefined = typeValue {
                        explicitType = nil
                    } else {
                        let type = try context.string(typeValue)
                        guard sdpTypes.contains(type) else { throw JSError.type("Invalid RTCSdpType") }
                        explicitType = type
                    }
                    explicitSDP = try optionalNonNullStringMember("sdp", in: dict, context: context)
                } else {
                    explicitType = nil
                    explicitSDP = nil
                }
                try connection.setLocalDescription(
                    type: explicitType,
                    sdp: explicitSDP,
                    on: peerObject,
                    sessionDescriptionPrototype: sessionPrototype,
                    context: context,
                    events: events
                )
                return .undefined
            }
        }

        // setRemoteDescription(description) and legacy (description, successCb, failureCb)
        interface.method("setRemoteDescription", length: 1) {
            [weak context, weak events, weak sessionPrototype] receiver, arguments in
            guard let context, let events, let sessionPrototype else {
                throw JSError.host("Context closed")
            }
            return try promiseOrLegacyResult(
                arguments: arguments,
                style: .trailingCallbacks,
                in: context,
                events: events
            ) { _ in
                let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                    receiver,
                    expected: "RTCPeerConnection"
                )
                guard let input = arguments.first, case .object = input else {
                    throw JSError.type("RTCSessionDescriptionInit is required")
                }
                let typeValue = try context.property("type", of: input)
                if case .undefined = typeValue {
                    throw JSError.type("RTCSessionDescriptionInit.type is required")
                }
                let type = try context.string(typeValue)
                guard sdpTypes.contains(type) else { throw JSError.type("Invalid RTCSdpType") }
                let sdp = try stringMember("sdp", in: input, context: context)
                try connection.setRemoteDescription(
                    type: type,
                    sdp: sdp,
                    on: peerObject,
                    sessionDescriptionPrototype: sessionPrototype,
                    context: context,
                    events: events
                )
                return .undefined
            }
        }

        // addIceCandidate(candidate?) and legacy (candidate, successCb, failureCb)
        interface.method("addIceCandidate", length: 0) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            return try promiseOrLegacyResult(
                arguments: arguments,
                style: .trailingCallbacks,
                in: context,
                events: events
            ) { _ in
                let connection: ScriptRTCPeerConnection = try require(
                    receiver,
                    expected: "RTCPeerConnection"
                )
                let input = try dictionary(arguments.first ?? .undefined, name: "RTCIceCandidateInit")
                let candidateString = try optionalNonNullStringMember(
                    "candidate",
                    in: input,
                    context: context
                )
                let sdpMid = try optionalStringMember("sdpMid", in: input, context: context)
                let sdpMLineIndex = try optionalUnsignedShort("sdpMLineIndex", in: input, context: context)
                let usernameFragment = try optionalStringMember(
                    "usernameFragment",
                    in: input,
                    context: context
                )
                try connection.addIceCandidate(
                    candidateString: candidateString,
                    sdpMid: sdpMid,
                    sdpMLineIndex: sdpMLineIndex,
                    usernameFragment: usernameFragment
                )
                return .undefined
            }
        }

        // Configuration & introspection methods
        interface.method("getConfiguration", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            return try configurationObject(for: connection, in: context)
        }
        interface.method("setConfiguration", length: 0) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Context closed") }
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            let parsed = try parseConfiguration(arguments.first ?? .undefined, in: context)
            try connection.setConfiguration(
                parsed.configuration,
                certificates: parsed.certificates,
                certificatesProvided: parsed.certificatesProvided
            )
            return .undefined
        }
        interface.method("getStats", length: 0) {
            [weak context, weak statsReportPrototype] receiver, arguments in
            try promiseResult(in: context) { context, promise in
                guard let statsReportPrototype else { throw JSError.host("Context closed") }
                let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
                if let selector = arguments.first {
                    switch selector {
                    case .undefined, .null: break
                    default: throw JSError.type("Expected MediaStreamTrack or null")
                    }
                }
                let reportObject = context.makeHostObject(prototype: statsReportPrototype)
                reportObject.hostState = try connection.statsReport(in: context)
                try context.resolve(promise, with: .object(reportObject))
            }
        }
        interface.method("getSenders", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            return try context.makeArray(
                connection.rtpState.senders().compactMap { $0.wrapperObject }.map(JSValue.object)
            )
        }
        interface.method("getReceivers", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            return try context.makeArray(
                connection.rtpState.receivers().compactMap { $0.wrapperObject }.map(JSValue.object)
            )
        }
        interface.method("getTransceivers", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            return try context.makeArray(
                connection.rtpState.transceivers.compactMap { $0.wrapperObject }.map(JSValue.object)
            )
        }
        interface.method("addTrack", length: 1) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                receiver,
                expected: "RTCPeerConnection"
            )
            guard let trackValue = arguments.first else { throw JSError.type("MediaStreamTrack is required") }
            let (track, mediaTrack) = try ScriptMediaTrack.require(trackValue)
            let streams = try arguments.dropFirst().map { try ScriptMediaStream.require($0).0 }
            guard !connection.isClosed else {
                throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
            }
            if connection.rtpState.sender(for: track) != nil {
                throw JSHostException(
                    "InvalidAccessError",
                    "Track is already associated with this peer connection"
                )
            }
            if let sender = try connection.rtpState.reuseSender(
                for: track,
                kind: mediaTrack.kind.rawValue,
                streams: streams
            ) {
                connection.requestNegotiation(on: peerObject, events: events)
                return .object(sender)
            }
            let transceiver = try ScriptRTCRtpBindings.makeTransceiver(
                kind: mediaTrack.kind.rawValue,
                localTrack: track,
                streams: streams,
                direction: "sendrecv",
                encodings: [],
                peer: connection.rtpState,
                prototypes: rtpPrototypes,
                context: context,
                makeRemoteTrack: { kind in
                    guard let kind = ScriptMediaTrack.Kind(rawValue: kind) else { return nil }
                    if let bridge { return try ScriptMedia.makeRemoteTrack(kind: kind, in: bridge) }
                    return try ScriptMedia.makeRemoteTrack(kind: kind, in: context, events: events)
                }
            )
            guard let state = transceiver.hostState as? ScriptRTCRtpTransceiver,
                let sender = state.sender.wrapperObject
            else { throw JSError.host("RTCRtpSender was released") }
            connection.requestNegotiation(on: peerObject, events: events)
            return .object(sender)
        }
        interface.method("removeTrack", length: 1) { [weak events] receiver, arguments in
            let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                receiver,
                expected: "RTCPeerConnection"
            )
            guard let input = arguments.first,
                case .object(let object) = input,
                let sender = object.hostState as? ScriptRTCRtpSender
            else { throw JSError.type("Expected an RTCRtpSender") }
            guard !connection.isClosed else {
                throw JSHostException("InvalidStateError", "RTCPeerConnection is closed")
            }
            if try connection.rtpState.removeSender(sender), let events {
                connection.requestNegotiation(on: peerObject, events: events)
            }
            return .undefined
        }
        interface.method("addTransceiver", length: 1) { [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                receiver,
                expected: "RTCPeerConnection"
            )
            guard let first = arguments.first else { throw JSError.type("Media kind or track is required") }
            let kind: String
            let track: JSObject?
            if case .string = first {
                kind = try context.string(first)
                track = nil
            } else {
                let result = try ScriptMediaTrack.require(first)
                kind = result.1.kind.rawValue
                track = result.0
            }
            guard kind == "audio" || kind == "video" else { throw JSError.type("Invalid media kind") }
            let options = try dictionary(
                arguments.dropFirst().first ?? .undefined,
                name: "RTCRtpTransceiverInit"
            )
            let direction = try stringMember("direction", in: options, context: context, default: "sendrecv")
            guard ScriptRTCRtpTransceiver.directions.contains(direction) else {
                throw JSError.type("Invalid RTCRtpTransceiverDirection")
            }
            let streamValue = try options.map { try context.property("streams", of: $0) } ?? .undefined
            var streams: [JSObject] = []
            if case .undefined = streamValue {
                // The default is an empty stream list.
            } else {
                guard
                    try context.forEachIterable(
                        streamValue,
                        { streams.append(try ScriptMediaStream.require($0).0) }
                    )
                else {
                    throw JSError.type("RTCRtpTransceiverInit.streams must be iterable")
                }
            }
            let object = try ScriptRTCRtpBindings.makeTransceiver(
                kind: kind,
                localTrack: track,
                streams: streams,
                direction: direction,
                encodings: [],
                peer: connection.rtpState,
                prototypes: rtpPrototypes,
                context: context,
                makeRemoteTrack: { kind in
                    guard let kind = ScriptMediaTrack.Kind(rawValue: kind) else { return nil }
                    if let bridge { return try ScriptMedia.makeRemoteTrack(kind: kind, in: bridge) }
                    return try ScriptMedia.makeRemoteTrack(kind: kind, in: context, events: events)
                }
            )
            connection.requestNegotiation(on: peerObject, events: events)
            return .object(object)
        }
        interface.method("restartIce", length: 0) { [weak events] receiver, _ in
            let (peerObject, connection): (JSObject, ScriptRTCPeerConnection) = try requireObject(
                receiver,
                expected: "RTCPeerConnection"
            )
            if let events { connection.restartIce(on: peerObject, events: events) }
            return .undefined
        }
        interface.method("close", length: 0) { receiver, _ in
            let connection: ScriptRTCPeerConnection = try require(receiver, expected: "RTCPeerConnection")
            connection.close()
            return .undefined
        }
    }
}
