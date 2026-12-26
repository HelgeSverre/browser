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
    /// Reads the file that was opened to its end and finishes the transfer.
    func read(_ deliver: (Data) throws -> Void) async throws
    /// Returns free bytes available at `path` if the server advertises space queries (`AVBL` / `statvfs`).
    func availableSpace(at path: Data?) async throws -> Int64?
    /// Reads the target of a symbolic link at `path` when the server supports link resolution.
    func readLink(at path: Data) async throws -> Data?
    /// Immediately closes underlying streams and marks the client unusable. Safe to call from cancellation handlers.
    func close()
    /// Gracefully ends the session when closing an idle connection.
    func quit() async
}

extension FileServerClient {
    func readLink(at path: Data) async throws -> Data? { nil }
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
