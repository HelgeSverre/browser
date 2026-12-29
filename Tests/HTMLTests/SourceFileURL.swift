import Foundation

/// The location on disk of the source file that `#filePath` names.
///
/// A build that shares its cache between checkouts compiles each path below the package as a path
/// below a placeholder folder, so that every checkout produces the same output. Tests run in the
/// package folder, which stands in for the placeholder.
func sourceFileURL(_ path: String = #filePath) -> URL {
    let placeholder = "/^src/"
    guard path.hasPrefix(placeholder) else { return URL(fileURLWithPath: path) }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appending(path: String(path.dropFirst(placeholder.count)))
}
