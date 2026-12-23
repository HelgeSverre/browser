import Foundation

/// A login on a file server that serves one address and then ends.
protocol FileServerClient {
    /// Opens a file, or lists the directory that `path` names with or without a slash at its end.
    func open(_ path: Data) async throws -> FileServerItem
    /// Reads the file that was opened to its end.
    func read(_ deliver: (Data) throws -> Void) async throws
}

enum FileServerItem {
    case file(size: Int64?)
    /// The path ends with a slash, so that names in the listing resolve against it.
    case directory(path: Data, FileListing)
}

extension Data {
    /// The path of a directory with the slash at its end.
    var asDirectory: Data { last == UInt8(ascii: "/") ? self : self + [UInt8(ascii: "/")] }
}
