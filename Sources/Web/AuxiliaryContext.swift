import Foundation
import Networking
import Synchronization

/// The owner runs these in order on its own executor. Each tab owns its Page,
/// including the initial document, and uses the same BrowserSession as its source.
package enum AuxiliaryCommand: Sendable {
    case open(AuxiliaryContext)
    case navigate(AuxiliaryContext, AuxiliaryNavigation)
    case close(AuxiliaryContext)
}

package struct AuxiliaryNavigation: Sendable, Equatable {
    package let url: URL
    package let source: URL
    package let replace: Bool
    let referrerPolicy: ReferrerPolicy
    let requestPolicy: ResourceRequestPolicy
    private let id = UUID()

    fileprivate init(_ request: WindowOpenRequest, url: URL, replace: Bool) {
        self.url = url
        source = request.source
        self.replace = replace
        referrerPolicy = request.referrerPolicy
        requestPolicy = request.requestPolicy
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// A host owns one context per top-level tab. The script call reserves a
/// document synchronously, then transfers it exactly once to the tab owner.
package final class AuxiliaryContext: Sendable {
    package let id = UUID()
    /// Placement in the host is independent of whether the document has an opener.
    package let openerID: UUID?
    fileprivate let allowWithoutActivation: Bool
    fileprivate let send: @Sendable (AuxiliaryCommand) -> Void

    fileprivate struct State {
        var window: WindowIdentity?
        var navigation: AuxiliaryNavigation?
        var closed = false
    }

    fileprivate let state = Mutex(State())
    private let initial = Mutex<Page?>(nil)

    package init(
        allowWithoutActivation: Bool = false,
        send: @escaping @Sendable (AuxiliaryCommand) -> Void
    ) {
        self.allowWithoutActivation = allowWithoutActivation
        self.send = send
        openerID = nil
    }

    fileprivate init(parent: AuxiliaryContext, bridge: ScriptBridge, request: WindowOpenRequest) {
        allowWithoutActivation = parent.allowWithoutActivation
        send = parent.send
        openerID = parent.id
        let window = WindowIdentity(
            context: self,
            creator: request.noopener ? nil : bridge.windowDocument,
            name: request.targetName
        )
        state.withLock { $0.window = window }
        initial.withLock { $0 = Page.initialBlank(window: window, creator: bridge, request: request) }
    }

    package func takeInitialPage() -> sending Page? {
        initial.withLock {
            let page = $0
            $0 = nil
            return page
        }
    }

    package var isClosed: Bool { state.withLock { $0.closed } }
    package var isInitialBlank: Bool { state.withLock { $0.window?.isInitial == true } }

    package func close() {
        let window = state.withLock {
            let window = $0.window
            $0 = State(closed: true)
            return window
        }
        window?.retire()
        takeInitialPage()?.close()
    }

    package func cancelPendingNavigation() {
        state.withLock { $0.navigation = nil }
    }

    package func isCurrent(_ navigation: AuxiliaryNavigation) -> Bool {
        state.withLock { $0.navigation == navigation }
    }

    fileprivate func schedule(_ navigation: AuxiliaryNavigation, from source: WindowDocument) {
        guard
            state.withLock({ state in
                guard !state.closed else { return false }
                state.navigation = navigation
                return true
            })
        else { return }
        source.enqueue(.navigate(self, navigation))
    }

    /// A different origin or an isolation boundary gets a fresh identity before
    /// its first script runs. Retire the previous identity only at commit.
    func window(for response: Response) -> WindowIdentity {
        guard WindowOpenRequest.allowsAuxiliaryWindows(response) else { return WindowIdentity() }
        guard let origin = HTTPOrigin(response.url), let window = state.withLock({ $0.window }),
            window.context === self
        else {
            return WindowIdentity(context: self)
        }
        if window.active?.origin.httpOrigin == origin {
            return window
        }
        // HTML §7.4.2.2: clear window.name on cross-site top-level navigations with no peers,
        // while preserving it across same-site navigations or when an opener/auxiliary exists.
        let sameSite: Bool
        if let previousOrigin = window.active?.origin.httpOrigin,
            let previousOriginURL = URL(string: previousOrigin.serialized),
            previousOriginURL.scheme?.lowercased() == response.url.scheme?.lowercased(),
            let previousSite = ContentBlocker.site(of: previousOriginURL),
            let nextSite = ContentBlocker.site(of: response.url)
        {
            sameSite = previousSite == nextSite
        } else {
            sameSite = false
        }
        return WindowIdentity(
            context: self,
            name: (sameSite || window.hasPeers) ? window.name : ""
        )
    }

    func commit(
        _ document: WindowDocument,
        navigation: AuxiliaryNavigation?,
        log: NetworkLog.Navigation?,
        at time: ContinuousClock.Instant
    ) throws {
        let old = try state.withLock { state -> WindowIdentity? in
            guard !state.closed, navigation == nil || navigation == state.navigation else {
                throw CancellationError()
            }
            try log?.commit()
            let old = state.window
            state.window = document.window
            document.window.activate(document)
            return old === document.window ? nil : old
        }
        old?.retire()
        document.didActivate(at: time)
    }
}

extension WindowIdentity {
    func open(_ request: WindowOpenRequest, from bridge: ScriptBridge) -> WindowIdentity? {
        let source = bridge.windowDocument
        guard let context, !context.isClosed, source.window === self,
            source.consumeActivation(at: bridge.timers.now()) || context.allowWithoutActivation
        else { return nil }
        let child = AuxiliaryContext(parent: context, bridge: bridge, request: request)
        source.enqueue(.open(child))
        if let url = request.url {
            child.schedule(AuxiliaryNavigation(request, url: url, replace: true), from: source)
        }
        return request.noopener ? nil : child.state.withLock { $0.window }
    }

    @discardableResult
    func navigate(to url: URL, from bridge: ScriptBridge, replace: Bool) -> Bool {
        let source = bridge.windowDocument
        guard let context, wasOpened(by: source.window), source.origin == active?.origin,
            let request = WindowOpenRequest(navigatingTo: url, from: bridge)
        else { return false }
        context.schedule(AuxiliaryNavigation(request, url: url, replace: isInitial || replace), from: source)
        return true
    }

    func requestClose(from source: WindowDocument) {
        guard let context, context.openerID != nil,
            source.window === self || (wasOpened(by: source.window) && source.origin == active?.origin)
        else { return }
        source.enqueue(.close(context))
    }
}

extension WindowDocument {
    func hasRequestedClose(of target: WindowIdentity?) -> Bool {
        guard let context = target?.context else { return false }
        return commands.withLock {
            $0.contains { command in
                if case .close(let child) = command { return context === child }
                return false
            }
        }
    }

    func enqueue(_ command: AuxiliaryCommand) {
        commands.withLock { $0.append(command) }
    }

    /// End of the script task, including its microtask checkpoint. Provisional
    /// documents hold commands until they actually become the active document.
    func flushCommands() {
        guard let context = window.context, window.active === self else { return }
        let pending = commands.withLock {
            let batch = $0
            $0.removeAll()
            return batch
        }
        for command in pending {
            switch command {
            case .open(let child):
                guard !child.isClosed else { continue }
                child.state.withLock { $0.window }?.connect()
            case .navigate(let child, let navigation):
                guard child.isCurrent(navigation) else { continue }
            case .close(let child):
                guard !child.isClosed else { continue }
                child.close()
            }
            context.send(command)
        }
    }
}
