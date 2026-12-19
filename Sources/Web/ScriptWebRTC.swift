import Foundation
import JavaScript

private final class ScriptRTCSessionDescription {
    let type: String
    let sdp: String

    init(type: String, sdp: String) {
        self.type = type
        self.sdp = sdp
    }
}

private struct ParsedICECandidate {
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
        while index < tokens.count {
            guard tokens[index].allSatisfy(isTokenChar),
                tokens[index + 1].allSatisfy(isByteStringChar)
            else { return nil }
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
            tcpType: tcpType
        )
    }

    private static func isICEChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii)
            || (0x61...0x7A).contains(ascii) || ascii == 0x2B || ascii == 0x2F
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

private final class ScriptRTCIceCandidate {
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
        self.usernameFragment = usernameFragment
        self.relayProtocol = relayProtocol
        self.url = url
        self.parsed = candidate.isEmpty ? nil : ParsedICECandidate.parse(candidate)
    }
}

/// Standards-compliant WebRTC value and event interfaces exposed in Window realms.
/// RTCPeerConnection is omitted until a real ICE/DTLS/SCTP transport exists.
enum ScriptWebRTC {
    private static let sdpTypes: Set<String> = ["offer", "pranswer", "answer", "rollback"]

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

    private static func unsignedShort(_ value: JSValue, in context: JSContext) throws -> Int {
        let number = try context.number(value)
        guard number.isFinite else { return 0 }
        let truncated = number.rounded(.towardZero)
        let residue = truncated.truncatingRemainder(dividingBy: 65536)
        return Int(residue < 0 ? residue + 65536 : residue)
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

    private static func requireDescription(_ receiver: JSValue) throws -> ScriptRTCSessionDescription {
        guard case .object(let object) = receiver,
            let description = object.hostState as? ScriptRTCSessionDescription
        else { throw JSError.type("Expected an RTCSessionDescription") }
        return description
    }

    private static func requireCandidate(_ receiver: JSValue) throws -> ScriptRTCIceCandidate {
        guard case .object(let object) = receiver,
            let candidate = object.hostState as? ScriptRTCIceCandidate
        else { throw JSError.type("Expected an RTCIceCandidate") }
        return candidate
    }

    static func install(in context: JSContext, events: EventInterfaces) {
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
        sessionInterface.getter("type") { .string(try requireDescription($0).type) }
        sessionInterface.getter("sdp") { .string(try requireDescription($0).sdp) }
        sessionInterface.method("toJSON", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let description = try requireDescription(receiver)
            let object = try context.makeObject()
            object["type"] = .string(description.type)
            object["sdp"] = .string(description.sdp)
            return .object(object)
        }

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
        candidateInterface.getter("candidate") { .string(try requireCandidate($0).candidate) }
        candidateInterface.getter("sdpMid") {
            try requireCandidate($0).sdpMid.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("sdpMLineIndex") {
            try requireCandidate($0).sdpMLineIndex.map { .number(Double($0)) } ?? .null
        }
        candidateInterface.getter("foundation") {
            try requireCandidate($0).parsed.map { .string($0.foundation) } ?? .null
        }
        candidateInterface.getter("component") {
            try requireCandidate($0).parsed?.component.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("priority") {
            try requireCandidate($0).parsed.map { .number(Double($0.priority)) } ?? .null
        }
        candidateInterface.getter("address") {
            try requireCandidate($0).parsed.map { .string($0.address) } ?? .null
        }
        candidateInterface.getter("protocol") {
            try requireCandidate($0).parsed.map { .string($0.protocolName) } ?? .null
        }
        candidateInterface.getter("port") {
            try requireCandidate($0).parsed.map { .number(Double($0.port)) } ?? .null
        }
        candidateInterface.getter("type") {
            try requireCandidate($0).parsed.map { .string($0.type) } ?? .null
        }
        candidateInterface.getter("tcpType") {
            try requireCandidate($0).parsed?.tcpType.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relatedAddress") {
            try requireCandidate($0).parsed?.relatedAddress.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relatedPort") {
            try requireCandidate($0).parsed?.relatedPort.map { .number(Double($0)) } ?? .null
        }
        candidateInterface.getter("usernameFragment") {
            try requireCandidate($0).usernameFragment.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("relayProtocol") {
            try requireCandidate($0).relayProtocol.map(JSValue.string) ?? .null
        }
        candidateInterface.getter("url") {
            try requireCandidate($0).url.map(JSValue.string) ?? .null
        }
        candidateInterface.method("toJSON", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Context closed") }
            let candidate = try requireCandidate(receiver)
            let object = try context.makeObject()
            object["candidate"] = .string(candidate.candidate)
            object["sdpMid"] = candidate.sdpMid.map(JSValue.string) ?? .null
            object["sdpMLineIndex"] = candidate.sdpMLineIndex.map { .number(Double($0)) } ?? .null
            object["usernameFragment"] = candidate.usernameFragment.map(JSValue.string) ?? .null
            return .object(object)
        }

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
                    _ = try requireCandidate(value)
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
    }
}
