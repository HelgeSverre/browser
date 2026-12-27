import Foundation

/// A logged-in connection to an FTP or SFTP server that can run serialized commands until closed.
package protocol FileServerClient: AnyObject, Sendable {
    /// Features advertised by the server during login.
    var capabilities: FileServerCapabilities { get }
    /// Whether the connection is still clean and open for another command.
    var isUsable: Bool { get }
    /// Whether a file transfer was opened and has not yet finished reading.
    var hasOpenTransfer: Bool { get }
    /// Opens a file, or lists the directory that `path` names with or without a slash at its end.
    func open(_ path: Data) async throws -> FileServerItem
    /// Opens a file for reading starting at `offset` bytes (when supported) and returns its total size if known.
    func openForRead(at path: Data, offset: UInt64) async throws -> Int64?
    /// Reads the file that was opened to its end and finishes the transfer.
    func read(_ deliver: (Data) throws -> Void) async throws
    /// Uploads bytes from `source` to `path`, starting at `offset` when resuming a partial upload.
    func writeFile(
        at path: Data,
        offset: UInt64,
        source: @Sendable () async throws -> Data?
    ) async throws
    /// Sets the modification timestamp at `path` when the server supports it (`MFMT` / `SETSTAT`).
    func setModifiedTime(_ date: Date, at path: Data) async throws
    /// Returns free bytes available at `path` if the server advertises space queries (`AVBL` / `statvfs`).
    func availableSpace(at path: Data?) async throws -> Int64?
    /// Reads the target of a symbolic link at `path` when the server supports link resolution.
    func readLink(at path: Data) async throws -> Data?
    /// Lists the directory named by `path` (with or without a trailing slash) without opening a file transfer.
    func listDirectory(at path: Data) async throws -> (path: Data, listing: FileListing)
    /// Queries metadata for a single path. Returns `nil` if the path does not exist.
    func entryInfo(at path: Data, followLinks: Bool) async throws -> FileListing.Entry?
    /// Creates a new directory at `path`.
    func makeDirectory(at path: Data) async throws
    /// Renames or moves `source` to `destination`. When `replaceExisting` is true, servers that
    /// advertise an atomic replace extension (such as `posix-rename@openssh.com`) use it.
    func rename(from source: Data, to destination: Data, replaceExisting: Bool) async throws
    /// Removes a regular file or symbolic link (never recurses into directories).
    func removeFile(at path: Data) async throws
    /// Removes an empty directory.
    func removeDirectory(at path: Data) async throws
    /// Changes the POSIX permission mode bits at `path`.
    func setMode(_ mode: UInt16, at path: Data) async throws
    /// Copies a file server-side when supported (e.g. SFTP `copy-data`).
    func copyData(from source: Data, to destination: Data, replaceExisting: Bool) async throws
    /// Immediately closes underlying streams and marks the client unusable. Safe to call from cancellation handlers.
    func close()
    /// Gracefully ends the session when closing an idle connection.
    func quit() async
}

extension FileServerClient {
    func openForRead(at path: Data, offset: UInt64) async throws -> Int64? {
        guard case .file(let size) = try await open(path) else {
            close()
            throw URLError(.fileIsDirectory)
        }
        return size
    }
    func writeFile(
        at path: Data,
        offset: UInt64,
        source: @Sendable () async throws -> Data?
    ) async throws {
        throw URLError(.unsupportedURL, saying: "Uploading is not supported here.")
    }
    func setModifiedTime(_ date: Date, at path: Data) async throws {
        throw URLError(.unsupportedURL, saying: "Setting modification time is not supported here.")
    }
    func readLink(at path: Data) async throws -> Data? { nil }
    func listDirectory(at path: Data) async throws -> (path: Data, listing: FileListing) {
        switch try await open(path.isEmpty ? path : path.asDirectory) {
        case .directory(let resolved, let listing): return (resolved, listing)
        case .file:
            close()
            throw URLError(.fileIsDirectory)
        }
    }
    func entryInfo(at path: Data, followLinks: Bool) async throws -> FileListing.Entry? { nil }
    func makeDirectory(at path: Data) async throws {
        throw URLError(.unsupportedURL, saying: "Creating folders is not supported here.")
    }
    func rename(from source: Data, to destination: Data, replaceExisting: Bool) async throws {
        throw URLError(.unsupportedURL, saying: "Renaming is not supported here.")
    }
    func removeFile(at path: Data) async throws {
        throw URLError(.unsupportedURL, saying: "Deleting is not supported here.")
    }
    func removeDirectory(at path: Data) async throws {
        throw URLError(.unsupportedURL, saying: "Deleting folders is not supported here.")
    }
    func setMode(_ mode: UInt16, at path: Data) async throws {
        throw URLError(.unsupportedURL, saying: "Changing permissions is not supported here.")
    }
    func copyData(from source: Data, to destination: Data, replaceExisting: Bool) async throws {
        throw URLError(.unsupportedURL, saying: "Server-side copying is not supported here.")
    }
    func quit() async { close() }
}

package enum FileServerItem: Sendable {
    case file(size: Int64?)
    /// The path ends with a slash, so that names in the listing resolve against it.
    case directory(path: Data, FileListing)
}

extension Data {
    /// The path of a directory with the slash at its end.
    var asDirectory: Data { last == UInt8(ascii: "/") ? self : self + [UInt8(ascii: "/")] }
}
