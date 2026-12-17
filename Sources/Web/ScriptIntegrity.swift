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

extension Response {
    func verifyScriptIntegrity(_ metadata: String, from document: URL) throws {
        guard !metadata.isEmpty else { return }
        // Fetch cannot verify a null body, including an opaque response.
        let sameOrigin = !crossedOrigin && matchesCSPOrigin(url, document)
        guard status != 204, status != 205,
            isCORS || sameOrigin || url.scheme?.lowercased() == "data"
        else { throw BrowserSessionError.policyRejected }

        let whitespace = CharacterSet(charactersIn: " \t\n\u{c}\r")
        var candidates: [ScriptHash: [String]] = [:]
        for item in metadata.unicodeScalars.split(whereSeparator: whitespace.contains) {
            let expression = item.prefix { $0 != "?" }
            let parts = expression.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard let algorithm = ScriptHash(rawValue: String(parts[0])) else { continue }
            candidates[algorithm, default: []].append(parts.count > 1 ? String(parts[1]) : "")
        }
        for algorithm in ScriptHash.allCases {
            guard let expected = candidates[algorithm] else { continue }
            let actual = algorithm.digest(data)
            guard expected.contains(where: { $0.utf8.elementsEqual(actual.utf8) }) else {
                throw BrowserSessionError.policyRejected
            }
            return
        }
    }
}
