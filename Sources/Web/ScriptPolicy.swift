import Foundation
import Networking

/// Enforced CSP decisions for classic script elements.
///
/// This focused policy supports `script-src-elem`, `script-src` and
/// `default-src`. Every serialized policy must allow a script. It deliberately
/// declines nonce, hash and `strict-dynamic` policies because this engine does
/// not yet validate element nonces or script digests.
struct ScriptPolicy: Sendable {
    private let documentURL: URL
    private var sourceLists: [SourceList]

    init(documentURL: URL, headerValues: [String]) {
        self.documentURL = documentURL
        sourceLists = headerValues
            .flatMap(splitPolicies)
            .compactMap(SourceList.init(serialized:))
    }

    mutating func enforce(meta value: String) {
        if let list = SourceList(serialized: value) { sourceLists.append(list) }
    }

    var allowsInlineScript: Bool {
        sourceLists.allSatisfy(\.allowsInline)
    }

    /// Existing script loading only permits same-origin classic scripts. Keep
    /// that boundary inside the policy so it applies equally to redirect hops.
    private func allowsExternalScript(at url: URL) -> Bool {
        sameOrigin(url, documentURL)
            && sourceLists.allSatisfy { $0.allowsExternal(url, documentURL: documentURL) }
    }

    var externalScriptRequestPolicy: ResourceRequestPolicy {
        ResourceRequestPolicy { url in allowsExternalScript(at: url) }
    }
}

private struct SourceList: Sendable {
    let tokens: [String]

    init?(serialized: String) {
        var directives: [String: [String]] = [:]
        for segment in serialized.split(separator: ";", omittingEmptySubsequences: false) {
            let fields = segment.split(whereSeparator: { $0.isWhitespace })
            guard let name = fields.first?.lowercased(), !directives.keys.contains(name) else { continue }
            directives[name] = fields.dropFirst().map(String.init)
        }
        if let elements = directives["script-src-elem"] {
            tokens = elements
        } else if let scripts = directives["script-src"] {
            tokens = scripts
        } else if let fallback = directives["default-src"] {
            tokens = fallback
        } else {
            return nil
        }
    }

    var allowsInline: Bool {
        guard !requiresUnsupportedAuthorization else { return false }
        return tokens.contains { $0.caseInsensitiveCompare("'unsafe-inline'") == .orderedSame }
    }

    func allowsExternal(_ url: URL, documentURL: URL) -> Bool {
        guard !requiresUnsupportedAuthorization else { return false }
        return tokens.contains { sourceMatches($0, url: url, documentURL: documentURL) }
    }

    private var requiresUnsupportedAuthorization: Bool {
        tokens.contains {
            let token = $0.lowercased()
            return token.hasPrefix("'nonce-") || token.hasPrefix("'sha") || token == "'strict-dynamic'"
        }
    }
}

private func sourceMatches(_ source: String, url: URL, documentURL: URL) -> Bool {
    let normalized = source.lowercased()
    switch normalized {
    case "'self'":
        return sameOrigin(url, documentURL)
    case "*":
        return true
    case "'none'", "'unsafe-inline'", "'strict-dynamic'":
        return false
    default:
        break
    }
    if normalized.hasSuffix(":"), !normalized.contains("/") {
        return url.scheme?.caseInsensitiveCompare(String(normalized.dropLast())) == .orderedSame
    }
    return hostSourceMatches(source, url: url, documentURL: documentURL)
}

private func hostSourceMatches(_ source: String, url: URL, documentURL: URL) -> Bool {
    var value = source
    var expectedScheme: String?
    if let separator = value.range(of: "://") {
        expectedScheme = String(value[..<separator.lowerBound]).lowercased()
        value = String(value[separator.upperBound...])
    }
    let pathStart = value.firstIndex(of: "/")
    let authority = String(value[..<(pathStart ?? value.endIndex)])
    let sourcePath = pathStart.map { String(value[$0...]) } ?? ""
    guard !authority.isEmpty, let targetHost = url.host?.lowercased() else { return false }

    let authorityParts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let hostPattern = authorityParts[0].lowercased()
    if authorityParts.count == 2 {
        let port = authorityParts[1]
        if port != "*" {
            guard let expectedPort = UInt16(port), effectivePort(url) == Int(expectedPort) else { return false }
        }
    } else if let port = url.port, port != defaultPort(url) {
        return false
    }
    guard
        expectedScheme.map({ url.scheme?.caseInsensitiveCompare($0) == .orderedSame })
            ?? (url.scheme?.caseInsensitiveCompare(documentURL.scheme ?? "") == .orderedSame),
        hostMatches(hostPattern, targetHost)
    else { return false }

    guard !sourcePath.isEmpty, sourcePath != "/" else { return true }
    return sourcePath.hasSuffix("/") ? url.path.hasPrefix(sourcePath) : url.path == sourcePath
}

private func hostMatches(_ pattern: String, _ host: String) -> Bool {
    if pattern == "*" { return true }
    if pattern.hasPrefix("*.") {
        let suffix = pattern.dropFirst(2)
        return host != suffix && host.hasSuffix("." + suffix)
    }
    return host == pattern
}

private func sameOrigin(_ left: URL, _ right: URL) -> Bool {
    guard left.scheme?.caseInsensitiveCompare(right.scheme ?? "") == .orderedSame else { return false }
    if left.isFileURL, right.isFileURL { return true }
    return (left.host ?? "").caseInsensitiveCompare(right.host ?? "") == .orderedSame
        && effectivePort(left) == effectivePort(right)
}

private func effectivePort(_ url: URL) -> Int? {
    url.port ?? defaultPort(url)
}

private func defaultPort(_ url: URL) -> Int? {
    switch url.scheme?.lowercased() {
    case "http": return 80
    case "https": return 443
    default: return nil
    }
}

private func splitPolicies(_ value: String) -> [String] {
    // CSP fields serialize separate enforced policies with commas. Source
    // expressions do not use commas, so this can happen before token parsing.
    value.split(separator: ",", omittingEmptySubsequences: true).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
