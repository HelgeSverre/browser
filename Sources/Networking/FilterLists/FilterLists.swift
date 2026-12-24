import ContentBlocking
import Foundation

/// Keeps a profile's filter lists current and gives their rules to its content blocker.
package actor FilterLists {
    /// The id of the user's own rules in the engine.
    package static let userListID = "my-filters"

    package struct Status: Equatable, Sendable {
        package var record: FilterListRecord?
        /// What the list contributes, once compiled.
        package var summary: FilterSummary?
    }

    private let blocker: ContentBlocker
    private var store: FilterListStore
    private var subscriptions: [FilterSubscription] = []
    /// Lists in use that have no readable files.
    private var absent: Set<String> = []
    /// Whether an earlier launch left lists to read.
    package nonisolated let hasStoredLists: Bool
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let spread: @Sendable () -> Double
    /// Operations run one after another, so that a changed choice never meets a half-finished update.
    private var last: Task<Void, Never>?
    private var schedule: Task<Void, Never>?
    private let changes: AsyncStream<Void>.Continuation
    /// Yields after anything that `status` or `isUpdating` shows has changed.
    package nonisolated let updates: AsyncStream<Void>
    package private(set) var isUpdating = false

    /// - Parameters:
    ///   - directory: The `adblocker` folder of the profile, or nil to keep everything in memory.
    ///   - spread: A number from 0 to 1 that keeps browsers from asking a server at the same moment.
    package init(
        directory: URL?,
        isReadOnly: Bool = false,
        blocker: ContentBlocker,
        now: @escaping @Sendable () -> Date = { Date() },
        spread: @escaping @Sendable () -> Double = { .random(in: 0...1) }
    ) {
        self.blocker = blocker
        self.now = now
        self.spread = spread
        let store = FilterListStore(directory: directory, isReadOnly: isReadOnly)
        self.store = store
        hasStoredLists = store.records.values.contains(where: \.isDownloaded)
        // A cache of its own would answer 200 where the server said 304, and the lists need no cookies.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpAdditionalHeaders = ["User-Agent": BrowserSession.userAgent]
        session = URLSession(configuration: configuration)
        (updates, changes) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        schedule?.cancel()
        session.invalidateAndCancel()
        changes.finish()
    }

    private func serially(_ operation: @escaping @Sendable (isolated FilterLists) async -> Void) async {
        let previous = last
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await operation(self)
        }
        last = task
        await task.value
    }

    // MARK: Choices

    /// Uses these lists from now on. Stored ones apply at once and the others when they arrive. A stored
    /// list that is due waits for the schedule, so that a launch loads pages first.
    package func use(_ subscriptions: [FilterSubscription]) async {
        await serially { lists in
            lists.subscriptions = subscriptions
            for id in lists.store.records.keys where !subscriptions.contains(where: { $0.id == id }) {
                try? lists.store.remove(id)
            }
            lists.compile()
            await lists.update(
                subscriptions.filter { lists.absent.contains($0.id) && lists.isDue($0) },
                isForced: false
            )
        }
    }

    package var userRules: String { store.userRules }

    package func setUserRules(_ text: String) async throws {
        try store.setUserRules(text)
        await serially { $0.compile() }
    }

    package func status(of id: String) -> Status {
        Status(record: store.records[id], summary: blocker.engine?.summaries[id])
    }

    private func compile() {
        var lists = subscriptions.compactMap { subscription in
            var list = store.list(subscription.id)
            list?.trust = subscription.trust
            return list
        }
        absent = Set(subscriptions.map(\.id)).subtracting(lists.map(\.id))
        let rules = store.userRules
        if !rules.isEmpty { lists.append(FilterList(id: Self.userListID, text: rules, trust: .scriptlets)) }
        blocker.install(FilterEngine(lists))
        changes.yield()
    }

    // MARK: Updates

    /// Looks for due lists soon after launch and then every hour. The clock keeps running while the
    /// computer sleeps, so a list that fell due overnight is fetched when it wakes.
    package func startSchedule(
        after delay: Duration = .seconds(120),
        every interval: Duration = .seconds(3600)
    ) {
        schedule?.cancel()
        schedule = Task { [weak self] in
            try? await Task.sleep(for: delay, clock: .continuous)
            while !Task.isCancelled {
                await self?.updateDue()
                try? await Task.sleep(for: interval, clock: .continuous)
            }
        }
    }

    package func stopSchedule() {
        schedule?.cancel()
        schedule = nil
    }

    package func updateDue() async {
        await serially { lists in
            await lists.update(lists.subscriptions.filter(lists.isDue), isForced: false)
        }
    }

    /// Asks every server now, also one that failed a moment ago.
    package func updateNow() async {
        await serially { await $0.update($0.subscriptions, isForced: true) }
    }

    private func isDue(_ subscription: FilterSubscription) -> Bool {
        guard let record = store.records[subscription.id], record.url == subscription.url else { return true }
        let now = now()
        // Dates like these come from a clock that was wrong. A failure since then has set a new date.
        if record.failures == 0, let checked = record.checkedAt, checked > now { return true }
        if let next = record.nextCheckAt, next > now + Self.longestWait * 1.1 { return true }
        if let next = record.nextCheckAt, next > now {
            // A list that failed waits for its turn even when it has no files yet.
            guard record.failures == 0 else { return false }
            guard let list = store.list(subscription.id) else { return true }
            // A new browser version can keep a section that includes another file.
            return FilterPreprocessor.includes(of: list, in: .current).contains { list.includes[$0] == nil }
        }
        return true
    }

    private func update(_ due: [FilterSubscription], isForced: Bool) async {
        guard !store.isReadOnly, !due.isEmpty else { return }
        isUpdating = true
        changes.yield()
        var changed = false
        for subscription in due {
            if await update(subscription, isForced: isForced) { changed = true }
            changes.yield()
        }
        isUpdating = false
        if changed { compile() } else { changes.yield() }
    }

    private static let hour: TimeInterval = 3600
    /// A mistake in a list or on its server must not end its updates, and a date thousands of years away
    /// cannot be saved.
    private static let longestWait: TimeInterval = 30 * 24 * hour

    /// Returns whether the list's rules changed.
    private func update(_ subscription: FilterSubscription, isForced: Bool) async -> Bool {
        let id = subscription.id
        var record =
            store.records[id].flatMap { $0.url == subscription.url ? $0 : nil }
            ?? FilterListRecord(url: subscription.url)
        // Files that are gone or damaged must come back whole, so nothing conditional is sent for them.
        let stored = record.current == nil ? nil : store.files(of: id)
        do {
            let download = try await download(subscription.url, record: record, stored: stored)
            guard !Task.isCancelled else { return false }
            let metadata = FilterListMetadata(Array(download.files[""] ?? Data()))
            let now = now()
            if download.hasChanged {
                if !isForced, let old = record.modified, let new = metadata.modified, old <= now, new < old {
                    throw FilterListError.older
                }
                let list = FilterList(id: id, files: download.files)
                guard (FilterEngine([list]).summaries[id]?.applied ?? 0) > 0 else {
                    throw FilterListError.noRules
                }
            }
            record.title = metadata.title
            record.homepage = metadata.homepage.flatMap(URL.init(string:))
            record.modified = metadata.modified
            record.files = download.records
            record.checkedAt = now
            record.failures = 0
            record.lastError = nil
            // Four hours protects the servers from a list that asks for more.
            let interval = min(max(metadata.expires ?? 7 * 24 * Self.hour, 4 * Self.hour), Self.longestWait)
            record.nextCheckAt = now + interval * (1 + spread() / 10)
            if download.hasChanged {
                try store.install(download.files, as: id, record)
            } else {
                try store.update(id, record)
            }
            return download.hasChanged
        } catch {
            record.failures += 1
            record.lastError = Self.describe(error)
            // Eight doublings pass a day, and a larger exponent would overflow in time.
            let delay = min(Self.hour * pow(2, Double(min(record.failures - 1, 8))), 24 * Self.hour)
            var retryAfter: TimeInterval = 0
            if case FilterListError.status(_, let wait?) = error { retryAfter = wait }
            record.nextCheckAt = now() + min(max(delay, retryAfter), Self.longestWait)
            try? store.update(id, record)
            return false
        }
    }

    private struct Download {
        var files: [String: Data] = [:]
        var records: [String: FilterListRecord.File] = [:]
        var hasChanged: Bool
    }

    /// Fetches the main file and everything it includes. Included files change on their own, so each is
    /// asked for even when the main file has not changed. One failure fails the list, because a list
    /// without one of its parts can block more than its author intended.
    private func download(
        _ url: URL,
        record: FilterListRecord,
        stored: [String: Data]?
    ) async throws -> Download {
        var download = Download(hasChanged: stored == nil)
        var next = [""]
        while !next.isEmpty {
            for path in next {
                let address = path.isEmpty ? url : URL(string: path, relativeTo: url)?.absoluteURL
                guard let address else { throw FilterListError.include(path) }
                let old = stored?[path]
                let known = old == nil ? nil : record.files[path]
                if let (data, file) = try await fetch(address, known: known) {
                    if file.sha256 != record.files[path]?.sha256 { download.hasChanged = true }
                    download.files[path] = data
                    download.records[path] = file
                } else if let old, let known {
                    download.files[path] = old
                    download.records[path] = known
                } else {
                    throw FilterListError.status(304, retryAfter: nil)
                }
            }
            let list = FilterList(id: "", files: download.files)
            next = FilterPreprocessor.includes(of: list, in: .current).filter { download.files[$0] == nil }
        }
        if Set(download.files.keys) != Set(record.files.keys) { download.hasChanged = true }
        return download
    }

    /// A `Retry-After` field holds seconds or a date.
    private func delay(_ field: String) -> TimeInterval? {
        if let seconds = UInt64(field.trimmingCharacters(in: .whitespaces)) { return TimeInterval(seconds) }
        return parseHTTPDate(field)?.timeIntervalSince(now())
    }

    /// Returns nil when the server says that the file has not changed.
    private func fetch(
        _ url: URL,
        known: FilterListRecord.File?
    ) async throws -> (Data, FilterListRecord.File)? {
        guard Self.isAllowed(url) else { throw FilterListError.insecure }
        var request = URLRequest(url: url)
        // One of the usual servers sends no ETag, so both conditions go out.
        request.setValue(known?.etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(known?.lastModified, forHTTPHeaderField: "If-Modified-Since")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, let final = http.url, Self.isAllowed(final) else {
            throw FilterListError.insecure
        }
        if http.statusCode == 304, known != nil { return nil }
        guard http.statusCode == 200 else {
            throw FilterListError.status(
                http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(delay)
            )
        }
        guard let first = data.first(where: { !$0.isASCIISpace }),
            let last = data.last(where: { !$0.isASCIISpace })
        else { throw FilterListError.empty }
        // An error page that came with a status of 200.
        if first == UInt8(ascii: "<"), last == UInt8(ascii: ">") { throw FilterListError.notAList }
        return (
            data,
            FilterListRecord.File(
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                sha256: digest(data)
            )
        )
    }

    /// Whoever can change a list on its way can decide what every page loads.
    package static func isAllowed(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" || (url.scheme?.lowercased() == "http" && url.isLoopbackAddress)
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case FilterListError.status(429, _), FilterListError.status(503, _): "The server is busy."
        case FilterListError.status(404, _), FilterListError.status(410, _): "The server has no such list."
        case FilterListError.status(let status, _): "The server answered \(status)."
        case FilterListError.insecure: "The address is not secure."
        case FilterListError.empty, FilterListError.noRules: "The file has no rules."
        case FilterListError.notAList: "The file is a web page, not a list."
        case FilterListError.older: "The server has an older copy."
        case FilterListError.include(let path): "The list names a file that cannot be loaded: \(path)."
        default: error.localizedDescription
        }
    }
}

private enum FilterListError: Error {
    case status(Int, retryAfter: TimeInterval?)
    case insecure, empty, notAList, noRules, older
    case include(String)
}

extension UInt8 {
    fileprivate var isASCIISpace: Bool { self == 0x20 || (0x09...0x0D).contains(self) }
}
