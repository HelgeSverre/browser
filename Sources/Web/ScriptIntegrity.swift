import CryptoKit
import Foundation
import Networking

/// SRI compares canonical base64 strings for the strongest supported algorithm.
/// A malformed value still selects its algorithm, so it cannot authorize a fallback.
private enum ScriptHash: String, CaseIterable {
    case sha512, sha384, sha256

    func digest(_ data: Data) -> String {
        switch self {
        case .sha512: Data(SHA512.hash(data: data)).base64EncodedString()
        case .sha384: Data(SHA384.hash(data: data)).base64EncodedString()
        case .sha256: Data(SHA256.hash(data: data)).base64EncodedString()
        }
    }
}

/// SRI §3.3.2. Items with an unknown algorithm are not metadata.
private func parseIntegrity(_ metadata: String) -> [(algorithm: ScriptHash, value: String)] {
    let whitespace = CharacterSet(charactersIn: " \t\n\u{c}\r")
    return metadata.unicodeScalars.split(whereSeparator: whitespace.contains).compactMap { item in
        let expression = item.prefix { $0 != "?" }
        let parts = expression.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard let algorithm = ScriptHash(rawValue: String(parts[0])) else { return nil }
        return (algorithm, parts.count > 1 ? String(parts[1]) : "")
    }
}

extension CSPSourceList {
    /// CSP §6.7.2.4. The policy must list every hash that the response could match.
    /// The integrity check on the response then enforces them.
    func matchesIntegrity(_ metadata: String) -> Bool {
        let hashes = parseIntegrity(metadata)
        return !hashes.isEmpty
            && hashes.allSatisfy { contains(algorithm: $0.algorithm.rawValue, value: $0.value) }
    }
}

extension Response {
    func verifyScriptIntegrity(_ metadata: String, from document: URL) throws {
        guard !metadata.isEmpty else { return }
        // Fetch cannot verify a null body, including an opaque response.
        let sameOrigin = !crossedOrigin && matchesCSPOrigin(url, document)
        guard status != 204, status != 205,
            isCORS || sameOrigin || url.scheme?.lowercased() == "data"
        else { throw BrowserSessionError.policyRejected }

        let candidates = Dictionary(grouping: parseIntegrity(metadata), by: { $0.algorithm })
        for algorithm in ScriptHash.allCases {
            guard let expected = candidates[algorithm] else { continue }
            let actual = algorithm.digest(data)
            guard expected.contains(where: { $0.value.utf8.elementsEqual(actual.utf8) }) else {
                throw BrowserSessionError.policyRejected
            }
            return
        }
    }
}
