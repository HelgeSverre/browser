import Automation
import Foundation
import Profile
import Web

/// One tab's answers to every capability a page may ask for.
///
/// Every permission question in a tab goes through here: media capture, sound output, and the
/// engine's permission provider. An answer is looked up in this order: the answer an automation client
/// set, the answer given during this visit, the answer remembered in the profile, the profile's
/// fallback for sites with no answer. When
/// none decides, the request waits in ``pending`` until the user answers it in the window.
///
/// Answers are kept per site: the origin of the page in the address field, also when a frame on that
/// page asks. Pages read their state synchronously on their document's executor, so the answers live
/// behind a lock; the queue of waiting requests belongs to the main actor.
final class TabPermissions: @unchecked Sendable {
    enum State: Sendable, Equatable {
        case granted, denied, prompt
    }

    /// What the site panel shows for one capability.
    enum Standing: Equatable {
        case ask, allowed, blocked, allowedThisVisit, blockedThisVisit
    }

    /// What the user asks of a request to share a window or screen.
    enum SurfaceAction: Sendable {
        case cancel, retry
    }

    /// A question waiting for the user.
    @MainActor final class Request: Identifiable {
        enum Kind {
            /// Allow or refuse the capabilities.
            case answer
            /// Pick one of the named options, starting from `selected`.
            case choice(options: [String], selected: Int)
            /// Share a window or screen. The macOS picker is where the user consents, so the request
            /// has nothing to allow: it shows who asks and can be cancelled.
            case surface(SurfaceStage)
        }

        enum SurfaceStage: Equatable {
            /// The macOS picker is open.
            case choosing
            /// macOS refused the browser. The page keeps waiting until the user tries again or cancels.
            case withheld
        }

        let id = UUID()
        let origin: String
        let capabilities: [SiteCapability]
        fileprivate(set) var kind: Kind
        /// A quiet request shows only a chip until the user opens it, or until the page asks again after
        /// a click.
        fileprivate(set) var isQuiet: Bool
        fileprivate let epoch: Int
        fileprivate var answers: [@Sendable (State) -> Void] = []
        fileprivate var choice: (@Sendable (Int?) -> Void)?
        fileprivate var surface: (id: UUID, act: @Sendable (SurfaceAction) -> Void)?
        /// Whether the page asked for the computer's sound, so the request offers it.
        fileprivate(set) var offersAudio = false
        /// Whether the user turned the computer's sound on for this request. Off until they do.
        fileprivate(set) var sharesAudio = false

        fileprivate init(
            origin: String,
            capabilities: [SiteCapability],
            kind: Kind,
            isQuiet: Bool,
            epoch: Int
        ) {
            self.origin = origin
            self.capabilities = capabilities
            self.kind = kind
            self.isQuiet = isQuiet
            self.epoch = epoch
        }
    }

    private struct Answers {
        /// Answers given during this visit, by origin. True allows.
        var visit: [String: [SiteCapability: Bool]] = [:]
        /// Capabilities a remembered answer or the fallback refused during this visit, by origin.
        var refused: [String: Set<SiteCapability>] = [:]
        /// Running captures, by origin.
        var live: [String: [SiteCapability: Int]] = [:]
        /// The device the user picked in a prompt, by capability.
        var devices: [SiteCapability: String] = [:]
        /// Counts navigations, so a request made by a replaced document can be told apart.
        var epoch = 0
        /// Requests from before this epoch come from a document the tab no longer shows.
        var oldestEpoch = 0
    }

    /// How every opaque origin is serialized. Sandboxed pages share it without sharing an identity,
    /// so an answer for one of them would reach all the others.
    private static let opaqueOrigin = "null"

    private let lock = NSLock()
    private var answers = Answers()
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private let ledger: PermissionLedger
    private let automation: AutomationPermissions
    @MainActor private(set) var pending: [Request] = []
    /// Called on the main actor after anything the window shows may have changed.
    @MainActor var onChange: (() -> Void)?

    /// - Parameter automation: The answers an automation client set, shared by every tab of the browser.
    @MainActor init(
        remembered: Store<SitePermissions>,
        automation: AutomationPermissions = AutomationPermissions()
    ) {
        self.automation = automation
        ledger = PermissionLedger(remembered)
        ledger.onChange = { [weak self] in self?.notifyMainActorChange() }
    }

    // MARK: - Asked from a page, on any thread

    func state(of capability: SiteCapability, origin: String) -> State {
        // A client that drives the browser answers in place of the user.
        if let name = capability.permissionName, let set = automation.state(for: name, origin: origin) {
            switch set {
            case .granted: return .granted
            case .denied: return .denied
            case .prompt: break
            }
        }
        guard origin != Self.opaqueOrigin else { return .denied }
        if let allowed = lock.withLock({ answers.visit[origin]?[capability] }) {
            return allowed ? .granted : .denied
        }
        guard let stored = capability.stored else { return .prompt }
        switch ledger.answer(for: stored, site: origin) {
        case .allow: return .granted
        case .block: return .denied
        case nil: return ledger.fallback(for: stored) == .block ? .denied : .prompt
        }
    }

    /// Resolves a request for every capability at once: refused when any is refused, granted when all
    /// are, and otherwise put to the user. `completion` runs exactly once, on any thread.
    func request(
        _ capabilities: [SiteCapability],
        origin: String,
        hasActivation: Bool,
        completion: @escaping @Sendable (State) -> Void
    ) {
        let states = capabilities.map { ($0, state(of: $0, origin: origin)) }
        let refused = states.filter { $0.1 == .denied }.map(\.0)
        guard refused.isEmpty else {
            lock.withLock { answers.refused[origin, default: []].formUnion(refused) }
            completion(.denied)
            notify()
            return
        }
        let unanswered = states.filter { $0.1 == .prompt }.map(\.0)
        guard !unanswered.isEmpty else {
            completion(.granted)
            return
        }
        let epoch = lock.withLock { answers.epoch }
        // A notification request made without a click must not interrupt the user.
        let isQuiet = unanswered == [.notifications] && !hasActivation
        Task { @MainActor in
            if let waiting = self.pending.first(where: {
                $0.origin == origin && $0.capabilities == unanswered && $0.choice == nil
                    && $0.surface == nil && $0.epoch == epoch
            }) {
                waiting.answers.append(completion)
                if waiting.isQuiet, !isQuiet {
                    waiting.isQuiet = false
                    self.onChange?()
                }
                return
            }
            let request = Request(
                origin: origin,
                capabilities: unanswered,
                kind: .answer,
                isQuiet: isQuiet,
                epoch: epoch
            )
            request.answers = [completion]
            self.enqueue(request)
        }
    }

    /// Asks the user to pick one of `options` for `capability`. The choice is never remembered.
    /// `completion` receives nil when the user picks nothing.
    func choose(
        _ capability: SiteCapability,
        from options: [String],
        selected: Int,
        origin: String,
        completion: @escaping @Sendable (Int?) -> Void
    ) {
        guard origin != Self.opaqueOrigin else { return completion(nil) }
        let epoch = lock.withLock { answers.epoch }
        Task { @MainActor in
            let request = Request(
                origin: origin,
                capabilities: [capability],
                kind: .choice(options: options, selected: selected),
                isQuiet: false,
                epoch: epoch
            )
            request.choice = completion
            self.enqueue(request)
        }
    }

    /// The macOS picker opens for a page of `origin`, for the first time or after the user asked to
    /// try again. The request waits in the queue until `surfaceSettled`. `act` runs when the user
    /// cancels it or tries again, and with `cancel` when the tab drops the request.
    @MainActor func choosingSurface(
        _ id: UUID,
        origin: String,
        offersAudio: Bool = false,
        act: @escaping @Sendable (SurfaceAction) -> Void
    ) {
        if let waiting = pending.first(where: { $0.surface?.id == id }) {
            waiting.kind = .surface(.choosing)
            onChange?()
            return
        }
        let request = Request(
            origin: origin,
            capabilities: [.screen],
            kind: .surface(.choosing),
            isQuiet: false,
            epoch: lock.withLock { answers.epoch }
        )
        request.surface = (id, act)
        request.offersAudio = offersAudio
        enqueue(request)
    }

    /// The user turned the computer's sound on or off for a request to share. It applies to what
    /// they pick next and is never remembered.
    @MainActor func shareAudio(_ on: Bool, with request: Request) {
        guard request.offersAudio, request.sharesAudio != on,
            pending.contains(where: { $0.id == request.id })
        else { return }
        request.sharesAudio = on
        onChange?()
    }

    /// Whether the user turned the computer's sound on for the request to share that waits.
    @MainActor func surfaceSharesAudio(_ id: UUID) -> Bool {
        pending.first { $0.surface?.id == id }?.sharesAudio == true
    }

    /// macOS refused to let the browser share. The request stays, now offering to try again.
    @MainActor func surfaceWithheld(_ id: UUID) {
        guard let waiting = pending.first(where: { $0.surface?.id == id }) else { return }
        waiting.kind = .surface(.withheld)
        onChange?()
    }

    /// The request to share ended: sharing started, or the picker was cancelled or failed.
    @MainActor func surfaceSettled(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.surface?.id == id }) else { return }
        pending.remove(at: index)
        onChange?()
    }

    /// Opens the macOS picker again for a request macOS refused.
    @MainActor func retry(_ request: Request) {
        guard case .surface(.withheld) = request.kind, pending.contains(where: { $0.id == request.id })
        else { return }
        request.surface?.act(.retry)
    }

    /// A capture started for `origin`.
    func began(_ capability: SiteCapability, origin: String) {
        lock.withLock { answers.live[origin, default: [:]][capability, default: 0] += 1 }
        notify()
    }

    /// A running capture changed what it shows, such as another shared window.
    func captureChanged() { notify() }

    /// A capture ended. An answer given for one visit covers camera and microphone only while they run.
    func ended(_ capability: SiteCapability, origin: String) {
        let cleared = lock.withLock { () -> Bool? in
            guard let count = answers.live[origin]?[capability] else { return nil }
            if count > 1 {
                answers.live[origin]?[capability] = count - 1
                return false
            }
            answers.live[origin]?[capability] = nil
            if answers.live[origin]?.isEmpty == true { answers.live[origin] = nil }
            if capability == .camera || capability == .microphone {
                let hadVisitAnswer = answers.visit[origin]?[capability] != nil
                answers.visit[origin]?[capability] = nil
                return hadVisitAnswer
            }
            return false
        }
        guard let cleared else { return }
        if cleared {
            notifyStateChange()
        } else {
            notify()
        }
    }

    /// Withdraws an answer given during this visit, for instance when macOS refuses the device.
    func withdraw(_ capabilities: [SiteCapability], origin: String) {
        let cleared = lock.withLock { () -> Bool in
            var removed = false
            for capability in capabilities {
                if answers.visit[origin]?[capability] != nil { removed = true }
                answers.visit[origin]?[capability] = nil
            }
            return removed
        }
        if cleared {
            notifyStateChange()
        } else {
            notify()
        }
    }

    /// The unique identifier of the device the user picked in a prompt.
    func preferredDevice(for capability: SiteCapability) -> String? {
        lock.withLock { answers.devices[capability] }
    }

    func prefer(device: String?, for capability: SiteCapability) {
        lock.withLock { answers.devices[capability] = device }
    }

    // MARK: - Shown in the window

    /// The capabilities capturing now, in declaration order, with the origin that runs each.
    var live: [(capability: SiteCapability, origin: String)] {
        let live = lock.withLock { answers.live }
        return SiteCapability.allCases.flatMap { capability in
            live.keys.sorted().filter { live[$0]?[capability] != nil }.map { (capability, $0) }
        }
    }

    /// The capabilities refused without a prompt during this visit.
    func refused(for origin: String) -> [SiteCapability] {
        let refused = lock.withLock { answers.refused[origin] ?? [] }
        return SiteCapability.allCases.filter(refused.contains)
    }

    func standing(of capability: SiteCapability, origin: String) -> Standing {
        if let allowed = lock.withLock({ answers.visit[origin]?[capability] }) {
            return allowed ? .allowedThisVisit : .blockedThisVisit
        }
        guard let stored = capability.stored else { return .ask }
        switch ledger.answer(for: stored, site: origin) {
        case .allow: return .allowed
        case .block: return .blocked
        case nil: return .ask
        }
    }

    /// Answers a waiting request. Remembering applies to capabilities whose answer can be stored; when
    /// the profile cannot be written, the answer holds for this visit.
    @MainActor func answer(_ request: Request, allow: Bool, remember: Bool) {
        guard remove(request) else { return }
        // A remembered answer lives in the profile alone, so editing it later takes effect at once.
        let remembered = request.capabilities.filter {
            $0.stored != nil && (remember || $0.isAlwaysRemembered) && !ledger.isReadOnly
        }
        lock.withLock {
            for capability in request.capabilities {
                if !remembered.contains(capability) {
                    answers.visit[request.origin, default: [:]][capability] = allow
                }
                if allow { answers.refused[request.origin]?.remove(capability) }
            }
        }
        for capability in remembered {
            guard let stored = capability.stored else { continue }
            ledger.set(allow ? .allow : .block, for: stored, site: request.origin)
        }
        for completion in request.answers { completion(allow ? .granted : .denied) }
        settleDecided()
        notifyMainActorChange()
    }

    /// Completes a choice request with the option at `index`.
    @MainActor func choose(_ index: Int, for request: Request) {
        guard remove(request) else { return }
        request.choice?(index)
        onChange?()
    }

    /// Refuses this one request and records nothing, so the site may ask again.
    @MainActor func dismiss(_ request: Request) {
        guard remove(request) else { return }
        finish(request)
        onChange?()
    }

    /// Changes the site's answer from the site panel. `nil` goes back to asking. When the profile cannot
    /// be written, the answer holds for this visit.
    @MainActor func set(_ answer: SitePermissions.Answer?, for capability: SiteCapability, origin: String) {
        lock.withLock {
            answers.visit[origin]?[capability] = nil
            if let answer, ledger.isReadOnly {
                answers.visit[origin, default: [:]][capability] = answer == .allow
            }
            answers.refused[origin]?.remove(capability)
        }
        if let stored = capability.stored { ledger.set(answer, for: stored, site: origin) }
        notifyMainActorChange()
    }

    /// An automation client changed its answers. Requests it now decides stop waiting.
    @MainActor func automationChanged() {
        settleDecided()
        notifyMainActorChange()
    }

    /// Completes the waiting requests that no longer need the user.
    @MainActor private func settleDecided() {
        for request in pending {
            guard case .answer = request.kind else { continue }
            let states = request.capabilities.map { state(of: $0, origin: request.origin) }
            guard !states.contains(.prompt) || states.contains(.denied), remove(request) else { continue }
            let state: State = states.contains(.denied) ? .denied : .granted
            for completion in request.answers { completion(state) }
        }
    }

    /// A navigation started. Requests made from now on belong to the next document.
    @MainActor func navigationBegan() {
        lock.withLock { answers.epoch += 1 }
    }

    /// The tab replaced its document. Answers for one visit last while the tab stays on the same origin;
    /// requests the replaced document left waiting are refused.
    @MainActor func committed(origin: String?) {
        let epoch = lock.withLock { () -> Int in
            answers.visit = answers.visit.filter { $0.key == origin }
            answers.refused = answers.refused.filter { $0.key == origin }
            answers.oldestEpoch = answers.epoch
            return answers.epoch
        }
        let stale = pending.filter { $0.epoch < epoch }
        pending.removeAll { $0.epoch < epoch }
        stale.forEach(finish)
        notifyMainActorChange()
    }

    /// The tab shows no document any more. Every answer for the visit and every waiting request ends.
    @MainActor func reset() {
        lock.withLock {
            answers.visit.removeAll()
            answers.refused.removeAll()
            answers.live.removeAll()
            answers.epoch += 1
            answers.oldestEpoch = answers.epoch
        }
        let waiting = pending
        pending.removeAll()
        waiting.forEach(finish)
        notifyMainActorChange()
    }

    @MainActor private func enqueue(_ request: Request) {
        // The document that asked may be gone by the time its request reaches the main actor.
        guard request.epoch >= lock.withLock({ answers.oldestEpoch }) else { return finish(request) }
        pending.append(request)
        onChange?()
    }

    @MainActor private func remove(_ request: Request) -> Bool {
        guard let index = pending.firstIndex(where: { $0.id == request.id }) else { return false }
        pending.remove(at: index)
        return true
    }

    @MainActor private func finish(_ request: Request) {
        for completion in request.answers { completion(.prompt) }
        request.choice?(nil)
        request.surface?.act(.cancel)
    }

    func addObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = handler }
        return token
    }

    func removeObserver(_ token: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: token) }
    }

    private func notifyObservers() {
        let snapshot = lock.withLock { Array(observers.values) }
        for handler in snapshot { handler() }
    }

    private func notifyStateChange() {
        notifyObservers()
        notify()
    }

    @MainActor private func notifyMainActorChange() {
        notifyObservers()
        onChange?()
    }

    private func notify() {
        Task { @MainActor in self.onChange?() }
    }
}
