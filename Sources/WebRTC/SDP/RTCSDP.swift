import Darwin
import Foundation

/// RFC 4566 parser and serializer for the SDP subset used by JSEP.
///
/// The parser preserves extension attributes. It does not assume a peer is a
/// particular browser, and it intentionally accepts media formats that this
/// process cannot itself decode so that negotiation can reject them later.
public enum RTCSDP {
    public static func parse(_ source: String) throws -> RTCSDPDocument {
        var parser = Parser(source: source)
        return try parser.parse()
    }

    public static func serialize(_ document: RTCSDPDocument) throws -> String {
        try validate(document)
        var lines = [
            "v=0",
            "o=\(document.origin.username) \(document.origin.sessionID) \(document.origin.sessionVersion) \(document.origin.networkType) \(document.origin.addressType) \(document.origin.unicastAddress)",
            "s=\(document.sessionName)",
            "t=\(document.timing.start) \(document.timing.stop)",
        ]
        if let connection = document.connection { lines.append(serialize(connection)) }
        lines.append(contentsOf: document.fields.map(serialize))
        for group in document.groups {
            lines.append("a=group:\(group.semantics) \(group.identificationTags.joined(separator: " "))")
        }
        if let semantic = document.msidSemantic {
            var value = semantic.semantic
            if !semantic.streamIDs.isEmpty { value += " " + semantic.streamIDs.joined(separator: " ") }
            lines.append("a=msid-semantic: \(value)")
        }
        appendTransport(document.transport, to: &lines)
        appendAttributes(document.attributes, to: &lines)
        for section in document.media {
            var port = String(section.port)
            if let portCount = section.portCount { port += "/\(portCount)" }
            lines.append(
                "m=\(section.kind.token) \(port) \(section.protocolName) \(section.formats.joined(separator: " "))"
            )
            if let connection = section.connection { lines.append(serialize(connection)) }
            lines.append(contentsOf: section.fields.map(serialize))
            if let mid = section.mid { lines.append("a=mid:\(mid)") }
            lines.append("a=\(section.direction.rawValue)")
            appendTransport(section.transport, to: &lines)
            if section.rtcpMux { lines.append("a=rtcp-mux") }
            if section.rtcpReducedSize { lines.append("a=rtcp-rsize") }
            for codec in section.codecs {
                var value = "\(codec.payloadType) \(codec.name)/\(codec.clockRate)"
                if let channels = codec.channels { value += "/\(channels)" }
                lines.append("a=rtpmap:\(value)")
                if let parameters = codec.formatParameters, !parameters.isEmpty {
                    lines.append("a=fmtp:\(codec.payloadType) \(parameters)")
                }
                for feedback in codec.feedback {
                    let parameter = feedback.parameter.map { " \($0)" } ?? ""
                    lines.append("a=rtcp-fb:\(codec.payloadType) \(feedback.type)\(parameter)")
                }
            }
            for extmap in section.extmaps.sorted(by: { $0.id < $1.id }) {
                var value = String(extmap.id)
                if let direction = extmap.direction { value += "/\(direction.rawValue)" }
                value += " \(extmap.uri)"
                if let attributes = extmap.attributes, !attributes.isEmpty { value += " \(attributes)" }
                lines.append("a=extmap:\(value)")
            }
            for stream in section.streamIDs {
                let track = stream.trackID.map { " \($0)" } ?? ""
                lines.append("a=msid:\(stream.streamID)\(track)")
            }
            for group in section.ssrcGroups {
                lines.append(
                    "a=ssrc-group:\(group.semantics) \(group.ssrcs.map(String.init).joined(separator: " "))"
                )
            }
            for item in section.ssrcAttributes {
                lines.append("a=ssrc:\(item.ssrc) \(serialize(item.attribute))")
            }
            if let port = section.sctpPort { lines.append("a=sctp-port:\(port)") }
            if let maximum = section.maxMessageSize { lines.append("a=max-message-size:\(maximum)") }
            appendAttributes(section.attributes, to: &lines)
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Inherit session-level transport values into a section where JSEP permits
    /// them, while retaining section attributes as the more specific source.
    public static func effectiveTransport(
        for section: RTCSDPMediaSection,
        in document: RTCSDPDocument
    ) throws -> RTCSDPTransportDescription {
        var result = document.transport
        let local = section.transport
        if let credentials = local.iceCredentials {
            result.iceCredentials = credentials
        }
        result.iceOptions.formUnion(local.iceOptions)
        if !local.fingerprints.isEmpty { result.fingerprints = local.fingerprints }
        if let role = local.setupRole { result.setupRole = role }
        if let tlsID = local.tlsID { result.tlsID = tlsID }
        result.candidates += local.candidates
        result.endOfCandidates = result.endOfCandidates || local.endOfCandidates
        guard result.hasCompleteICECredentials || section.isRejected else {
            throw RTCSDPError.incompleteICECredentials
        }
        return result
    }

    /// Returns whether both sides retained the identifiers of the active DTLS
    /// association. Matching IDs prove reuse. If either side omits an ID,
    /// RFC 8842 retains the pre-existing fingerprint and setup-role rules;
    /// ICE credentials alone do not select a new DTLS association.
    static func retainsDTLSAssociation(
        activeLocalTLSID: RTCDTLSTLSID?,
        activeRemoteTLSID: RTCDTLSTLSID?,
        localTransport: RTCSDPTransportDescription,
        remoteTransport: RTCSDPTransportDescription
    ) -> Bool {
        func matchesWhenPresent(_ active: RTCDTLSTLSID?, _ next: RTCDTLSTLSID?) -> Bool {
            guard let active, let next else { return true }
            return active == next
        }
        return matchesWhenPresent(activeLocalTLSID, localTransport.tlsID)
            && matchesWhenPresent(activeRemoteTLSID, remoteTransport.tlsID)
    }

    public static func validate(_ document: RTCSDPDocument) throws {
        var mids = Set<String>()
        for media in document.media {
            guard !media.protocolName.isEmpty else { throw RTCSDPError.invalidMediaDescription }
            if let mid = media.mid, !mids.insert(mid).inserted { throw RTCSDPError.duplicateMID(mid) }
        }
        for mid in document.bundledMediaIDs where !mids.contains(mid) {
            throw RTCSDPError.unknownBundleMID(mid)
        }
    }
}

extension RTCSDP {
    fileprivate static func appendTransport(_ transport: RTCSDPTransportDescription, to lines: inout [String])
    {
        if let credentials = transport.iceCredentials {
            lines.append("a=ice-ufrag:\(credentials.usernameFragment)")
            lines.append("a=ice-pwd:\(credentials.password)")
        }
        if !transport.iceOptions.isEmpty {
            lines.append("a=ice-options:\(transport.iceOptions.sorted().joined(separator: " "))")
        }
        for fingerprint in transport.fingerprints {
            lines.append("a=fingerprint:\(fingerprint.algorithm) \(fingerprint.value)")
        }
        if let setup = transport.setupRole { lines.append("a=setup:\(setup.rawValue)") }
        if let tlsID = transport.tlsID { lines.append("a=tls-id:\(tlsID.value)") }
        for candidate in transport.candidates { lines.append("a=candidate:\(serialize(candidate))") }
        if transport.endOfCandidates { lines.append("a=end-of-candidates") }
    }

    fileprivate static func appendAttributes(_ attributes: [RTCSDPAttribute], to lines: inout [String]) {
        lines.append(contentsOf: attributes.map { "a=\(serialize($0))" })
    }

    fileprivate static func serialize(_ attribute: RTCSDPAttribute) -> String {
        guard let value = attribute.value else { return attribute.name }
        return "\(attribute.name):\(value)"
    }

    fileprivate static func serialize(_ connection: RTCSDPConnection) -> String {
        "c=\(connection.networkType) \(connection.addressType) \(connection.address)"
    }

    fileprivate static func serialize(_ field: RTCSDPField) -> String { "\(field.type)=\(field.value)" }

    public static func serialize(_ candidate: RTCSDPCandidate) -> String {
        var tokens = [
            candidate.foundation,
            String(candidate.component),
            candidate.transport.uppercased(),
            String(candidate.priority),
            candidate.endpoint.descriptionWithoutPort,
            String(candidate.endpoint.port),
            "typ",
            candidate.type,
        ]
        if let related = candidate.relatedEndpoint {
            tokens += ["raddr", related.descriptionWithoutPort, "rport", String(related.port)]
        }
        if let tcpType = candidate.tcpType { tokens += ["tcptype", tcpType] }
        if let generation = candidate.generation { tokens += ["generation", String(generation)] }
        if let networkCost = candidate.networkCost { tokens += ["network-cost", String(networkCost)] }
        tokens += candidate.extensions
        return tokens.joined(separator: " ")
    }
}

extension ICEEndpoint {
    fileprivate var descriptionWithoutPort: String {
        switch host {
        case .ipv4(let address):
            "\(address >> 24).\((address >> 16) & 0xFF).\((address >> 8) & 0xFF).\(address & 0xFF)"
        case .ipv6(let octets, _):
            stride(from: 0, to: octets.count, by: 2).map { index in
                String(format: "%02x%02x", octets[index], octets[index + 1])
            }.joined(separator: ":")
        case .hostname(let name): name
        }
    }
}

private struct Parser {
    private let lines: [String]
    private var origin: RTCSDPOrigin?
    private var sessionName: String?
    private var timing: RTCSDPTiming?
    private var connection: RTCSDPConnection?
    private var groups: [RTCSDPGroup] = []
    private var msidSemantic: RTCSDPMSIDSemantic?
    private var transport = RTCSDPTransportDescription()
    private var attributes: [RTCSDPAttribute] = []
    private var fields: [RTCSDPField] = []
    private var media: [RTCSDPMediaSection] = []
    private var currentMedia: RTCSDPMediaSection?

    init(source: String) {
        // `\r\n` is a single extended grapheme cluster in Swift's `String`.
        // SDP defines its line delimiter in octets, so character-level splitting
        // would treat a complete CRLF-delimited document as one invalid line.
        let bytes = source.utf8
        var nextLineStart = bytes.startIndex
        var parsedLines: [String] = []
        for index in bytes.indices where bytes[index] == 0x0D || bytes[index] == 0x0A {
            if nextLineStart != index {
                parsedLines.append(String(decoding: bytes[nextLineStart..<index], as: UTF8.self))
            }
            nextLineStart = bytes.index(after: index)
        }
        if nextLineStart != bytes.endIndex {
            parsedLines.append(String(decoding: bytes[nextLineStart...], as: UTF8.self))
        }
        lines = parsedLines
    }

    mutating func parse() throws -> RTCSDPDocument {
        var hasVersion = false
        for (offset, line) in lines.enumerated() {
            guard line.utf8.count >= 2, let marker = line.utf8.first, marker >= 0x61, marker <= 0x7A else {
                throw RTCSDPError.invalidLine(offset + 1)
            }
            let equalIndex = line.index(after: line.startIndex)
            guard line[equalIndex] == "=" else { throw RTCSDPError.invalidLine(offset + 1) }
            let value = String(line.dropFirst(2))
            switch Character(String(UnicodeScalar(marker))) {
            case "v":
                guard !hasVersion, value == "0" else { throw RTCSDPError.invalidLine(offset + 1) }
                hasVersion = true
            case "o":
                guard origin == nil else { throw RTCSDPError.duplicateRequiredLine("o") }
                origin = try parseOrigin(value)
            case "s":
                guard sessionName == nil else { throw RTCSDPError.duplicateRequiredLine("s") }
                sessionName = value
            case "t":
                guard timing == nil else { throw RTCSDPError.duplicateRequiredLine("t") }
                timing = try parseTiming(value)
            case "m":
                appendCurrentMedia()
                currentMedia = try parseMedia(value)
            case "c":
                try parseConnection(value)
            case "a":
                try parseAttribute(value)
            default:
                let field = RTCSDPField(type: Character(String(UnicodeScalar(marker))), value: value)
                if currentMedia == nil { fields.append(field) } else { currentMedia?.fields.append(field) }
            }
        }
        appendCurrentMedia()
        guard hasVersion else { throw RTCSDPError.missingRequiredLine("v") }
        guard let origin else { throw RTCSDPError.missingRequiredLine("o") }
        guard let sessionName else { throw RTCSDPError.missingRequiredLine("s") }
        guard let timing else { throw RTCSDPError.missingRequiredLine("t") }
        let document = RTCSDPDocument(
            origin: origin,
            sessionName: sessionName,
            timing: timing,
            connection: connection,
            groups: groups,
            msidSemantic: msidSemantic,
            transport: transport,
            media: media,
            attributes: attributes,
            fields: fields
        )
        try RTCSDP.validate(document)
        return document
    }

    private mutating func appendCurrentMedia() {
        if var section = currentMedia {
            // RFC 3264 §5.1 orders formats on the m-line. The order of
            // rtpmap attributes carries no codec preference.
            var order: [UInt8: Int] = [:]
            for (index, format) in section.formats.enumerated() {
                if let payload = UInt8(format), order[payload] == nil { order[payload] = index }
            }
            section.codecs.sort {
                order[$0.payloadType, default: .max] < order[$1.payloadType, default: .max]
            }
            media.append(section)
        }
        currentMedia = nil
    }

    private func parseOrigin(_ value: String) throws -> RTCSDPOrigin {
        let fields = tokens(value)
        guard fields.count == 6, let sessionID = UInt64(fields[1]), let version = UInt64(fields[2]) else {
            throw RTCSDPError.invalidOrigin
        }
        return RTCSDPOrigin(
            username: fields[0],
            sessionID: sessionID,
            sessionVersion: version,
            networkType: fields[3],
            addressType: fields[4],
            unicastAddress: fields[5]
        )
    }

    private func parseTiming(_ value: String) throws -> RTCSDPTiming {
        let fields = tokens(value)
        guard fields.count == 2, let start = UInt64(fields[0]), let stop = UInt64(fields[1]) else {
            throw RTCSDPError.invalidTiming
        }
        return RTCSDPTiming(start: start, stop: stop)
    }

    private func parseMedia(_ value: String) throws -> RTCSDPMediaSection {
        let fields = tokens(value)
        guard fields.count >= 4 else { throw RTCSDPError.invalidMediaDescription }
        let portParts = fields[1].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let port = UInt16(portParts[0]), portParts.count <= 2 else {
            throw RTCSDPError.invalidMediaDescription
        }
        let count = portParts.count == 2 ? UInt16(portParts[1]) : nil
        guard portParts.count == 1 || count != nil else { throw RTCSDPError.invalidMediaDescription }
        return RTCSDPMediaSection(
            kind: .init(token: fields[0]),
            port: port,
            portCount: count,
            protocolName: fields[2],
            formats: Array(fields.dropFirst(3))
        )
    }

    private mutating func parseConnection(_ value: String) throws {
        let fields = tokens(value)
        guard fields.count == 3 else { throw RTCSDPError.invalidAttribute("c=\(value)") }
        let parsed = RTCSDPConnection(networkType: fields[0], addressType: fields[1], address: fields[2])
        if currentMedia == nil { connection = parsed } else { currentMedia?.connection = parsed }
    }

    private mutating func parseAttribute(_ value: String) throws {
        let split = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(split[0]).lowercased()
        let argument = split.count == 2 ? String(split[1]) : nil
        switch name {
        case "group":
            guard currentMedia == nil, let argument else { throw RTCSDPError.invalidAttribute(value) }
            let fields = tokens(argument)
            guard fields.count >= 2 else { throw RTCSDPError.invalidAttribute(value) }
            groups.append(.init(semantics: fields[0], identificationTags: Array(fields.dropFirst())))
        case "msid-semantic":
            guard currentMedia == nil, let argument else { throw RTCSDPError.invalidAttribute(value) }
            let fields = tokens(argument)
            guard !fields.isEmpty else { throw RTCSDPError.invalidAttribute(value) }
            msidSemantic = .init(semantic: fields[0], streamIDs: Array(fields.dropFirst()))
        case "ice-ufrag", "ice-pwd", "ice-options", "fingerprint", "setup", "tls-id", "candidate",
            "end-of-candidates":
            try parseTransportAttribute(name: name, argument: argument, original: value)
        case "mid":
            guard var section = currentMedia, let argument, !argument.isEmpty else {
                throw RTCSDPError.invalidAttribute(value)
            }
            section.mid = argument
            currentMedia = section
        case "sendrecv", "sendonly", "recvonly", "inactive":
            guard var section = currentMedia, let direction = RTCSDPDirection(rawValue: name) else {
                throw RTCSDPError.invalidAttribute(value)
            }
            section.direction = direction
            currentMedia = section
        case "rtcp-mux", "rtcp-rsize":
            guard var section = currentMedia else { throw RTCSDPError.invalidAttribute(value) }
            if name == "rtcp-mux" { section.rtcpMux = true } else { section.rtcpReducedSize = true }
            currentMedia = section
        case "rtpmap": try parseRTPMap(argument, original: value)
        case "fmtp": try parseFMTP(argument, original: value)
        case "rtcp-fb": try parseRTCPFeedback(argument, original: value)
        case "extmap": try parseExtMap(argument, original: value)
        case "msid": try parseMSID(argument, original: value)
        case "ssrc": try parseSSRC(argument, original: value)
        case "ssrc-group": try parseSSRCGroup(argument, original: value)
        case "sctp-port": try parseSCTPPort(argument, original: value)
        case "sctpmap": try parseLegacySCTPMap(argument, original: value)
        case "max-message-size": try parseMaxMessageSize(argument, original: value)
        default:
            appendUnknownAttribute(.init(name: name, value: argument))
        }
    }

    private mutating func parseTransportAttribute(name: String, argument: String?, original: String) throws {
        if currentMedia == nil {
            try applyTransportAttribute(name: name, argument: argument, original: original, to: &transport)
        } else {
            var section = currentMedia!
            try applyTransportAttribute(
                name: name,
                argument: argument,
                original: original,
                to: &section.transport
            )
            currentMedia = section
        }
    }

    private func applyTransportAttribute(
        name: String,
        argument: String?,
        original: String,
        to transport: inout RTCSDPTransportDescription
    ) throws {
        switch name {
        case "ice-ufrag":
            guard let argument, isICEUsernameFragment(argument) else {
                throw RTCSDPError.invalidAttribute(original)
            }
            if let existing = transport.iceCredentials, existing.usernameFragment != argument {
                throw RTCSDPError.conflictingTransportCredentials
            }
            transport.iceCredentials = .init(
                usernameFragment: argument,
                password: transport.iceCredentials?.password ?? ""
            )
        case "ice-pwd":
            guard let argument, isICEPassword(argument) else {
                throw RTCSDPError.invalidAttribute(original)
            }
            if let existing = transport.iceCredentials, !existing.password.isEmpty,
                existing.password != argument
            {
                throw RTCSDPError.conflictingTransportCredentials
            }
            transport.iceCredentials = .init(
                usernameFragment: transport.iceCredentials?.usernameFragment ?? "",
                password: argument
            )
        case "ice-options":
            guard let argument else { throw RTCSDPError.invalidAttribute(original) }
            transport.iceOptions.formUnion(tokens(argument).map { $0.lowercased() })
        case "fingerprint":
            guard let argument else { throw RTCSDPError.invalidAttribute(original) }
            let fields = tokens(argument)
            guard fields.count == 2 else { throw RTCSDPError.invalidAttribute(original) }
            transport.fingerprints.append(try .init(algorithm: fields[0], value: fields[1]))
        case "setup":
            guard let argument, let role = RTCDTLSSetupRole(rawValue: argument.lowercased()) else {
                throw RTCSDPError.invalidAttribute(original)
            }
            transport.setupRole = role
        case "tls-id":
            guard let argument else { throw RTCSDPError.invalidAttribute(original) }
            transport.tlsID = try RTCDTLSTLSID(value: argument)
        case "candidate":
            guard let argument else { throw RTCSDPError.invalidAttribute(original) }
            transport.candidates.append(try parseCandidate(argument))
        case "end-of-candidates":
            guard argument == nil || argument?.isEmpty == true else {
                throw RTCSDPError.invalidAttribute(original)
            }
            transport.endOfCandidates = true
        default: throw RTCSDPError.invalidAttribute(original)
        }
    }

    private mutating func parseRTPMap(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = tokens(argument)
        guard fields.count == 2, let payloadType = UInt8(fields[0]) else {
            throw RTCSDPError.invalidAttribute(original)
        }
        let encoding = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard encoding.count == 2 || encoding.count == 3, let clockRate = UInt32(encoding[1]),
            !encoding[0].isEmpty
        else {
            throw RTCSDPError.invalidAttribute(original)
        }
        let channels = encoding.count == 3 ? UInt16(encoding[2]) : nil
        guard encoding.count == 2 || channels != nil else { throw RTCSDPError.invalidAttribute(original) }
        section.codecs.append(
            .init(
                payloadType: payloadType,
                name: String(encoding[0]),
                clockRate: clockRate,
                channels: channels
            )
        )
        currentMedia = section
    }

    private mutating func parseFMTP(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = splitFirstToken(argument)
        guard let payloadType = UInt8(fields.token), let value = fields.remainder else {
            throw RTCSDPError.invalidAttribute(original)
        }
        guard let index = section.codecs.firstIndex(where: { $0.payloadType == payloadType }) else {
            section.attributes.append(.init(name: "fmtp", value: argument))
            currentMedia = section
            return
        }
        section.codecs[index].formatParameters = value
        currentMedia = section
    }

    private mutating func parseRTCPFeedback(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = tokens(argument)
        guard fields.count >= 2 else { throw RTCSDPError.invalidAttribute(original) }
        let payloadType = fields[0] == "*" ? nil : UInt8(fields[0])
        guard fields[0] == "*" || payloadType != nil else { throw RTCSDPError.invalidAttribute(original) }
        let feedback = RTCSDPFeedback(
            type: fields[1],
            parameter: fields.count > 2 ? fields.dropFirst(2).joined(separator: " ") : nil
        )
        if let payloadType, let index = section.codecs.firstIndex(where: { $0.payloadType == payloadType }) {
            section.codecs[index].feedback.append(feedback)
        } else {
            section.attributes.append(.init(name: "rtcp-fb", value: argument))
        }
        currentMedia = section
    }

    private mutating func parseExtMap(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let first = splitFirstToken(argument)
        guard let remainder = first.remainder else { throw RTCSDPError.invalidAttribute(original) }
        let idParts = first.token.split(separator: "/", maxSplits: 1)
        guard let id = UInt8(idParts[0]), id > 0 else {
            throw RTCSDPError.invalidAttribute(original)
        }
        let direction = idParts.count == 2 ? RTCSDPDirection(rawValue: String(idParts[1])) : nil
        guard idParts.count == 1 || direction != nil else { throw RTCSDPError.invalidAttribute(original) }
        let body = splitFirstToken(remainder)
        section.extmaps.append(
            .init(id: id, direction: direction, uri: body.token, attributes: body.remainder)
        )
        currentMedia = section
    }

    private mutating func parseMSID(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = tokens(argument)
        guard !fields.isEmpty else { throw RTCSDPError.invalidAttribute(original) }
        section.streamIDs.append(.init(streamID: fields[0], trackID: fields.count > 1 ? fields[1] : nil))
        currentMedia = section
    }

    private mutating func parseSSRC(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let first = splitFirstToken(argument)
        guard let ssrc = UInt32(first.token), let remainder = first.remainder else {
            throw RTCSDPError.invalidAttribute(original)
        }
        let attributeParts = remainder.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard !attributeParts[0].isEmpty else { throw RTCSDPError.invalidAttribute(original) }
        section.ssrcAttributes.append(
            .init(
                ssrc: ssrc,
                attribute: .init(
                    name: String(attributeParts[0]),
                    value: attributeParts.count == 2 ? String(attributeParts[1]) : nil
                )
            )
        )
        currentMedia = section
    }

    private mutating func parseSSRCGroup(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = tokens(argument)
        guard fields.count >= 2, let ssrcs = parseUInt32s(fields.dropFirst()) else {
            throw RTCSDPError.invalidAttribute(original)
        }
        section.ssrcGroups.append(.init(semantics: fields[0], ssrcs: ssrcs))
        currentMedia = section
    }

    private mutating func parseSCTPPort(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument, let port = UInt16(argument) else {
            throw RTCSDPError.invalidAttribute(original)
        }
        section.sctpPort = port
        currentMedia = section
    }

    private mutating func parseLegacySCTPMap(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument else { throw RTCSDPError.invalidAttribute(original) }
        let fields = tokens(argument)
        guard fields.count >= 2, let port = UInt16(fields[0]),
            fields[1].caseInsensitiveCompare("webrtc-datachannel") == .orderedSame
        else {
            throw RTCSDPError.invalidAttribute(original)
        }
        section.sctpPort = port
        // Preserve the legacy syntax as an extension while exposing its port in
        // the structured model used by a modern data-channel association.
        section.attributes.append(.init(name: "sctpmap", value: argument))
        currentMedia = section
    }

    private mutating func parseMaxMessageSize(_ argument: String?, original: String) throws {
        guard var section = currentMedia, let argument, let maximum = UInt64(argument) else {
            throw RTCSDPError.invalidAttribute(original)
        }
        section.maxMessageSize = maximum
        currentMedia = section
    }

    private mutating func appendUnknownAttribute(_ attribute: RTCSDPAttribute) {
        if currentMedia == nil {
            attributes.append(attribute)
        } else {
            currentMedia?.attributes.append(attribute)
        }
    }

    private func parseCandidate(_ value: String) throws -> RTCSDPCandidate {
        let fields = tokens(
            value.hasPrefix("candidate:") ? String(value.dropFirst("candidate:".count)) : value
        )
        guard fields.count >= 8, fields[6].lowercased() == "typ", let component = UInt16(fields[1]),
            let priority = UInt32(fields[3]), let port = UInt16(fields[5])
        else {
            throw RTCSDPError.invalidAttribute("candidate:\(value)")
        }
        let endpoint = parseEndpoint(fields[4], port: port)
        var relatedHost: String?
        var relatedPort: UInt16?
        var tcpType: String?
        var generation: UInt32?
        var networkCost: UInt16?
        var extensions: [String] = []
        var index = 8
        while index < fields.count {
            let key = fields[index].lowercased()
            guard index + 1 < fields.count else {
                extensions.append(fields[index])
                break
            }
            let item = fields[index + 1]
            switch key {
            case "raddr": relatedHost = item
            case "rport": relatedPort = UInt16(item)
            case "tcptype": tcpType = item
            case "generation": generation = UInt32(item)
            case "network-cost": networkCost = UInt16(item)
            default: extensions += [fields[index], item]
            }
            index += 2
        }
        let related: ICEEndpoint?
        if let relatedHost, let relatedPort {
            related = parseEndpoint(relatedHost, port: relatedPort)
        } else {
            related = nil
        }
        return RTCSDPCandidate(
            foundation: fields[0],
            component: component,
            transport: fields[2],
            priority: priority,
            endpoint: endpoint,
            type: fields[7],
            relatedEndpoint: related,
            tcpType: tcpType,
            generation: generation,
            networkCost: networkCost,
            extensions: extensions
        )
    }

    private func parseEndpoint(_ host: String, port: UInt16) -> ICEEndpoint {
        var inAddress = in_addr()
        if inet_pton(AF_INET, host, &inAddress) == 1 {
            return .init(host: .ipv4(UInt32(bigEndian: inAddress.s_addr)), port: port)
        }
        var inAddress6 = in6_addr()
        if inet_pton(AF_INET6, host, &inAddress6) == 1 {
            return .init(host: .ipv6(withUnsafeBytes(of: inAddress6) { Array($0) }, scopeID: 0), port: port)
        }
        return .init(host: .hostname(host), port: port)
    }

    private func isICEUsernameFragment(_ value: String) -> Bool {
        value.utf8.count >= 4 && value.utf8.count <= 256 && isICECharacterSequence(value)
    }

    private func isICEPassword(_ value: String) -> Bool {
        value.utf8.count >= 22 && value.utf8.count <= 256 && isICECharacterSequence(value)
    }

    private func isICECharacterSequence(_ value: String) -> Bool {
        value.utf8.allSatisfy { byte in
            (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
                || byte == 0x2B || byte == 0x2F
        }
    }

    private func tokens(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    private func splitFirstToken(_ value: String) -> (token: String, remainder: String?) {
        let trimmed = value.drop(while: { $0 == " " || $0 == "\t" })
        guard let space = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return (String(trimmed), nil)
        }
        let token = String(trimmed[..<space])
        let remainder = trimmed[space...].drop(while: { $0 == " " || $0 == "\t" })
        return (token, remainder.isEmpty ? nil : String(remainder))
    }

    private func parseUInt32s<S: Sequence>(_ values: S) -> [UInt32]? where S.Element == String {
        let source = Array(values)
        let parsed = source.compactMap(UInt32.init)
        return parsed.count == source.count ? parsed : nil
    }
}
