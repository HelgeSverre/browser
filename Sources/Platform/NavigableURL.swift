import Foundation

extension URL {
    /// Lowercased schemes that a tab can open, link to, bookmark, and save in history.
    public static let navigableSchemes: [String] = [
        "https", "http", "file", "gopher", "gemini", "ftp", "ftpes", "ftps", "sftp",
    ]

    public var isWebAddress: Bool {
        ["http", "https"].contains(scheme?.lowercased() ?? "") && host?.isEmpty == false
    }

    /// Whether the address names a Gopher server. `GopherAddress` checks the rest.
    public var isGopherAddress: Bool {
        scheme?.lowercased() == "gopher" && host?.isEmpty == false
    }

    /// Whether the address names a Gemini server. `GeminiRequest` checks the rest.
    public var isGeminiAddress: Bool {
        scheme?.lowercased() == "gemini" && host?.isEmpty == false
    }

    /// Whether the address names an FTP or SFTP server. `FileServerAddress` checks the rest.
    public var isFileServerAddress: Bool {
        ["ftp", "ftpes", "ftps", "sftp"].contains(scheme?.lowercased() ?? "") && host?.isEmpty == false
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
