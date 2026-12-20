import Darwin
import Foundation

/// Atomic replacement for private application data. Only regular files may be read or replaced.
package enum PrivateFile {
    private static func directoryPath(_ directory: URL) -> String {
        var path = directory.path(percentEncoded: false)
        // A trailing slash would make lstat follow a directory symlink.
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    package static func directoryExists(at directory: URL) throws -> Bool {
        var info = stat()
        guard lstat(directoryPath(directory), &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
        return true
    }

    package static func ensurePrivateDirectory(at directory: URL) throws {
        let path = directoryPath(directory)
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard try directoryExists(at: directory) else { throw CocoaError(.fileWriteNoPermission) }
        guard chmod(path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    package static func exists(at file: URL) throws -> Bool {
        var info = stat()
        guard lstat(file.path(percentEncoded: false), &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        return true
    }

    package static func read(at file: URL) throws -> Data? {
        guard try exists(at: file) else { return nil }
        return try Data(contentsOf: file)
    }

    package static func remove(at file: URL) throws {
        guard try exists(at: file) else { return }
        if unlink(file.path(percentEncoded: false)) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    package static func stagingPath(in directory: URL) -> String {
        directory.appending(path: ".\(UUID().uuidString).tmp").path(percentEncoded: false)
    }

    /// The staged file must be in the destination directory.
    package static func install(_ staged: String, at file: URL) throws {
        _ = try exists(at: file)
        guard rename(staged, file.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Writes and syncs a private file before installing it in place of the previous contents.
    package static func write(
        _ data: Data,
        to file: URL,
        beforeInstall: () throws -> Void = {}
    ) throws {
        let staged = stagingPath(in: file.deletingLastPathComponent())
        let descriptor = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(staged) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        try beforeInstall()
        try install(staged, at: file)
    }
}
