import Foundation
import Networking
import Profile

/// Runs the content blocker of a profile: the user's choices, the lists they need and their state.
@MainActor
final class AdBlocker {
    /// Ends when released.
    final class Observation {}

    let choices: Store<BlockerChoices>
    let catalogue: [CatalogueList]
    nonisolated let blocker = ContentBlocker()
    private let lists: FilterLists
    private(set) var statuses: [String: FilterLists.Status] = [:]
    private(set) var isUpdating = false
    /// Replaces the user's choice until the browser quits.
    private var override: Bool?
    private var isStarted = false
    private var usedLists: [FilterSubscription]?
    private var choicesObservation: Profile.Observation?
    private var following: Task<Void, Never>?
    private var observers: [(observation: () -> Observation?, handler: (Bool) -> Void)] = []

    init(profile: UserProfile, catalogue: [CatalogueList] = CatalogueList.standard) {
        self.catalogue = catalogue
        choices = profile.store("content-blocking", default: BlockerChoices())
        lists = FilterLists(
            directory: profile.storageDirectory?.appending(path: "adblocker"),
            isReadOnly: profile.isReadOnly,
            blocker: blocker
        )
        choicesObservation = choices.observe { [weak self] old, new in
            self?.apply()
            self?.notify(
                rowsChanged: old.addedLists != new.addedLists || old.allowedSites != new.allowedSites
            )
        }
        following = Task { [weak self, lists] in
            await self?.refresh()
            for await _ in lists.updates { await self?.refresh() }
        }
    }

    deinit { following?.cancel() }

    nonisolated func attach(to session: BrowserSession) {
        session.contentBlocker.withLock { $0 = blocker }
    }

    // MARK: Running

    var isOn: Bool { isStarted && (override ?? choices.value.isEnabled) }

    /// Nothing is read or downloaded before this.
    func start(override: Bool? = nil) {
        isStarted = true
        self.override = override
        apply()
    }

    func setOverride(_ isOn: Bool) { start(override: isOn) }

    private func apply() {
        blocker.excludedSites = choices.value.allowedSites
        guard isOn else {
            if blocker.isEnabled {
                blocker.isEnabled = false
                Task { [lists] in await lists.stopSchedule() }
            }
            return
        }
        if !blocker.isEnabled {
            if lists.hasStoredLists, blocker.engine == nil { blocker.expectRules() }
            blocker.isEnabled = true
            Task { [lists] in await lists.startSchedule() }
        }
        let wanted = subscriptions
        guard wanted != usedLists else { return }
        usedLists = wanted
        Task { [lists] in await lists.use(wanted) }
    }

    private var subscriptions: [FilterSubscription] {
        catalogue.filter(isUsed).map { FilterSubscription(id: $0.id, url: $0.url, trust: $0.trust) }
            + choices.value.addedLists.filter(isUsed).map(FilterSubscription.init(custom:))
    }

    private func refresh() async {
        var statuses: [String: FilterLists.Status] = [:]
        for subscription in subscriptions {
            statuses[subscription.id] = await lists.status(of: subscription.id)
        }
        statuses[FilterLists.userListID] = await lists.status(of: FilterLists.userListID)
        self.statuses = statuses
        isUpdating = await lists.isUpdating
        notify(rowsChanged: false)
    }

    func updateNow() { Task { [lists] in await lists.updateNow() } }

    var userRules: String { get async { await lists.userRules } }

    func setUserRules(_ text: String) async throws { try await lists.setUserRules(text) }

    // MARK: Lists

    func isUsed(_ list: CatalogueList) -> Bool { choices.value.lists[list.id] ?? list.isOnByDefault }

    func use(_ list: CatalogueList, _ isUsed: Bool) {
        choices.update { $0.lists[list.id] = isUsed == list.isOnByDefault ? nil : isUsed }
    }

    func isUsed(_ added: URL) -> Bool { choices.value.lists[FilterSubscription(custom: added).id] ?? true }

    func use(_ added: URL, _ isUsed: Bool) {
        choices.update { $0.lists[FilterSubscription(custom: added).id] = isUsed ? nil : false }
    }

    /// Returns why the address cannot be added.
    func add(_ address: String) -> String? {
        guard let url = URL(string: address), url.host(percentEncoded: false)?.isEmpty == false,
            FilterLists.isAllowed(url)
        else { return "Enter an address that starts with https://." }
        let known = catalogue.filter(isUsed).map(\.url) + choices.value.addedLists
        guard !known.contains(url) else { return "This list is already here." }
        choices.update { $0.addedLists.append(url) }
        return nil
    }

    func remove(_ url: URL) {
        choices.update {
            $0.addedLists.removeAll { $0 == url }
            $0.lists[FilterSubscription(custom: url).id] = nil
        }
    }

    /// How a list is named to the user, from the id that a rule carries.
    func title(of id: String) -> String {
        if id == FilterLists.userListID { return "My filters" }
        return catalogue.first { $0.id == id }?.title ?? statuses[id]?.record?.title ?? "a list you added"
    }

    // MARK: Sites

    /// The site that a page belongs to for the adblocker, or nil where it has nothing to do.
    func site(of url: URL?) -> String? {
        guard let url, url.scheme == "https" || url.scheme == "http" else { return nil }
        return ContentBlocker.site(of: url)
    }

    func blocks(on site: String) -> Bool { !choices.value.allowedSites.contains(site) }

    func setBlocks(_ blocks: Bool, on site: String) {
        choices.update {
            if blocks { $0.allowedSites.remove(site) } else { $0.allowedSites.insert(site) }
        }
    }

    // MARK: Observers

    /// Calls `handler` after a choice or the state of a list changed, and tells whether a list or site
    /// came or went.
    func observe(_ handler: @escaping (_ rowsChanged: Bool) -> Void) -> Observation {
        let observation = Observation()
        observers.append(({ [weak observation] in observation }, handler))
        return observation
    }

    private func notify(rowsChanged: Bool) {
        observers.removeAll { $0.observation() == nil }
        for observer in observers where observer.observation() != nil { observer.handler(rowsChanged) }
    }
}
