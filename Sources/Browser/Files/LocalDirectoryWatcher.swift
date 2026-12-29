import Darwin
import Dispatch
import Foundation

/// Watches a local directory with `DispatchSourceFileSystemObject` and notifies on the main actor
/// when entries are added, removed, renamed, or modified by another process.
@MainActor
final class LocalDirectoryWatcher {
    private let queue = DispatchQueue(label: "browser.local-directory-watcher", qos: .utility)
    private var source: (any DispatchSourceFileSystemObject)?
    private var debounceTask: Task<Void, Never>?
    private(set) var watchedPath: String?

    var onChange: (() -> Void)?

    deinit {
        source?.cancel()
        debounceTask?.cancel()
    }

    func watch(url: URL?) {
        let path = url?.path(percentEncoded: false)
        if path == watchedPath { return }
        stop()
        guard let path else { return }

        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        // Both handlers run on the watcher's queue, so they must not inherit the main actor.
        source.setEventHandler { @Sendable [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleNotify()
            }
        }
        source.setCancelHandler { @Sendable in
            close(fd)
        }
        self.source = source
        watchedPath = path
        source.resume()
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        source?.cancel()
        source = nil
        watchedPath = nil
    }

    private func scheduleNotify() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.source != nil else { return }
            self.onChange?()
        }
    }
}
