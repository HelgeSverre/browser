import CoreServices
import Darwin
import Foundation
import Synchronization

/// A writer can stage bytes before the tab receives its download. Track it from
/// response acceptance through publication or cleanup, independent of the UI.
package final class DownloadTransfers: Sendable {
    private struct State {
        var tasks: [Int: URLSessionTask] = [:]
        var closed = false
        var drained: (@MainActor @Sendable () -> Void)?
    }
    private let state = Mutex(State())

    func accept(_ task: URLSessionTask) throws {
        try state.withLock {
            guard !$0.closed else { throw CancellationError() }
            $0.tasks[task.taskIdentifier] = task
        }
    }

    func finish(_ task: URLSessionTask) {
        let drained = state.withLock { state -> (@MainActor @Sendable () -> Void)? in
            state.tasks[task.taskIdentifier] = nil
            guard state.tasks.isEmpty else { return nil }
            defer { state.drained = nil }
            return state.drained
        }
        if let drained { Task { @MainActor in drained() } }
    }

    /// Stop accepting new writers. Return true if the caller must wait for cleanup.
    @MainActor
    package func cancelForTermination(whenDrained: @escaping @MainActor @Sendable () -> Void) -> Bool {
        let tasks = state.withLock { state in
            state.closed = true
            if !state.tasks.isEmpty && state.drained == nil { state.drained = whenDrained }
            return Array(state.tasks.values)
        }
        for task in tasks { task.cancel() }
        return !tasks.isEmpty
    }
}

/// Once the session accepts the headers the response belongs to its own task.
public struct Download: Sendable {
    public enum State: Sendable, Equatable {
        case receiving(bytes: Int64, total: Int64?)
        case saved(URL)
        case cancelled
        case failed(String)
    }

    public let filename: String
    /// Absent when the server does not tell the size.
    public let total: Int64?
    public let updates: AsyncStream<State>
    let task: URLSessionDataTask

    /// The address of the file, without a login.
    public var url: URL? {
        guard let url = task.currentRequest?.url,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else { return nil }
        components.user = nil
        components.password = nil
        return components.url
    }

    public func cancel() {
        task.cancel()
    }
}

extension HTTPURLResponse {
    /// A successful response that carries the whole resource, so its body can become a file.
    var hasWholeBody: Bool { (200..<300).contains(statusCode) && ![204, 205, 206].contains(statusCode) }

    var isDownload: Bool {
        guard hasWholeBody else { return false }
        let disposition = value(forHTTPHeaderField: "Content-Disposition")?
            .prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        let type = value(forHTTPHeaderField: "Content-Type").flatMap { Response.mediaTypeEssence([$0]) }
        return disposition == "attachment" || type == "application/octet-stream"
    }

    /// Foundation handles quoted and encoded filenames. Treat the result only as a leaf name.
    var downloadFilename: String {
        var forbidden = CharacterSet.controlCharacters
        forbidden.formUnion(.newlines)
        forbidden.insert(charactersIn: "/\\:")
        let name = (suggestedFilename ?? "").components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return name.isEmpty ? "Download" : name
    }
}

/// Writes only to a new, private staging file. An exclusive rename publishes the
/// complete file without replacing an existing file or following a symlink.
struct DownloadWriter: Sendable {
    let folder: URL
    let filename: String
    /// The user chose this name and agreed to replace a file that has it.
    let replacesExisting: Bool
    let total: Int64?
    let updates: AsyncStream<Download.State>.Continuation
    private let temporary = ".\(UUID().uuidString).download"
    private var handle: FileHandle?
    private var bytes: Int64 = 0
    private var failure: Error?

    init(
        folder: URL,
        response: HTTPURLResponse,
        savedAs name: String? = nil,
        updates: AsyncStream<Download.State>.Continuation
    ) {
        self.folder = folder
        filename = name ?? response.downloadFilename
        replacesExisting = name != nil
        self.updates = updates
        let length = response.expectedContentLength
        total = length >= 0 && response.value(forHTTPHeaderField: "Content-Encoding") == nil ? length : nil
    }

    private var stagingURL: URL { folder.appending(path: temporary) }

    private mutating func openFile() throws -> FileHandle {
        if let handle { return handle }
        guard folder.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        guard !folder.path.utf8.contains(0) else { throw CocoaError(.fileWriteInvalidFileName) }
        let fd = open(stagingURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        handle = file
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        var url = stagingURL
        try url.setResourceValues(values)
        return file
    }

    mutating func append(_ data: Data) -> Bool {
        guard failure == nil else { return false }
        do {
            try openFile().write(contentsOf: data)
            bytes += Int64(data.count)
            updates.yield(.receiving(bytes: bytes, total: total))
            return true
        } catch {
            failure = error
            return false
        }
    }

    mutating func finish(error: Error?) {
        defer { updates.finish() }
        do {
            if let failure { throw failure }
            if let error { throw error }
            if let total, total != bytes { throw URLError(.networkConnectionLost) }
            try openFile().close()
            updates.yield(.saved(try publish()))
        } catch {
            if let handle {
                try? handle.close()
                unlink(stagingURL.path)
            }
            if (error as? URLError)?.code == .cancelled {
                updates.yield(.cancelled)
            } else {
                updates.yield(.failed(error.localizedDescription))
            }
        }
    }

    private func publish() throws -> URL {
        if replacesExisting {
            let url = folder.appending(component: filename, directoryHint: .notDirectory)
            guard rename(stagingURL.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return url
        }
        do {
            return try publish(as: filename)
        } catch let error as POSIXError where error.code == .ENAMETOOLONG {
            // Let the destination filesystem decide which names fit, including collision suffixes.
            return try publish(as: "Download")
        }
    }

    private func publish(as filename: String) throws -> URL {
        let base = (filename as NSString).deletingPathExtension
        let suffix = filename.dropFirst(base.count)
        var number = 1
        while true {
            let name = number == 1 ? filename : "\(base) (\(number))\(suffix)"
            let url = folder.appending(component: name, directoryHint: .notDirectory)
            if renamex_np(stagingURL.path, url.path, UInt32(RENAME_EXCL)) == 0 { return url }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            number += 1
        }
    }
}
