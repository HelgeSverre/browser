import Foundation

/// Known URL schemes handled across the engine and shell.
public enum URLScheme: String, CaseIterable, Sendable {
    case https, http, file, gopher, gemini, ftp, ftpes, ftps, sftp, data, blob, ws, wss, about

    /// Schemes that a tab can open, link to, bookmark, and save in history.
    public static let navigable: [Self] = [
        .https, .http, .file, .gopher, .gemini, .ftp, .ftpes, .ftps, .sftp,
    ]

    /// Parses a raw scheme string case-insensitively, avoiding allocation when already lowercase.
    public init?(rawScheme: String) {
        let normalized =
            rawScheme.utf8.allSatisfy { $0 < 0x41 || $0 > 0x5A }
            ? rawScheme : rawScheme.lowercased()
        self.init(rawValue: normalized)
    }
}

extension URL {
    /// Lowercased schemes that a tab can open, link to, bookmark, and save in history.
    public static let navigableSchemes: [String] = URLScheme.navigable.map(\.rawValue)

    /// The URL's scheme when it is one of the known `URLScheme` cases.
    public var knownScheme: URLScheme? {
        scheme.flatMap(URLScheme.init(rawScheme:))
    }

    /// Whether this URL's scheme matches `candidate` (case-insensitive).
    public func hasScheme(_ candidate: URLScheme) -> Bool {
        knownScheme == candidate
    }

    /// Whether this URL's scheme matches any of the given known schemes (case-insensitive).
    public func hasScheme(_ first: URLScheme, _ second: URLScheme, _ rest: URLScheme...) -> Bool {
        guard let known = knownScheme else { return false }
        return known == first || known == second || rest.contains(known)
    }

    public var isWebAddress: Bool {
        hasScheme(.http, .https) && host?.isEmpty == false
    }

    /// Whether the address names a Gopher server. `GopherAddress` checks the rest.
    public var isGopherAddress: Bool {
        hasScheme(.gopher) && host?.isEmpty == false
    }

    /// Whether the address names a Gemini server. `GeminiRequest` checks the rest.
    public var isGeminiAddress: Bool {
        hasScheme(.gemini) && host?.isEmpty == false
    }

    /// Whether the address names an FTP or SFTP server. `FileServerAddress` checks the rest.
    public var isFileServerAddress: Bool {
        hasScheme(.ftp, .ftpes, .ftps, .sftp) && host?.isEmpty == false
    }

    /// Whether this is a local `file://` address (empty or `localhost` host, with an absolute path).
    public var isFileAddress: Bool {
        guard isFileURL,
            absoluteString.lowercased().hasPrefix("file://"),
            path(percentEncoded: false).hasPrefix("/")
        else { return false }
        guard let host = host(percentEncoded: false), !host.isEmpty else { return true }
        return host.lowercased() == "localhost"
    }

    /// Whether a network document may reach this address through a script or form.
    public var isNetworkNavigable: Bool {
        isWebAddress || isGopherAddress || isGeminiAddress || isFileServerAddress
    }

    /// Whether a tab can open, link to, bookmark, or restore the address.
    /// Frames and subresources still require `isWebAddress`.
    public var isNavigable: Bool {
        isNetworkNavigable || isFileAddress
    }
}
