import Foundation
import Networking
import Synchronization
import Web

/// Each test owns a group of top-level documents. Only the driver touches
/// active pages. A navigation task transfers its prepared page exactly once.
package final class OfflineWindows {
    private final class Prepared: Sendable {
        private let page: Mutex<Page?>

        init(_ page: sending Page) {
            self.page = Mutex(page)
        }

        func take() -> sending Page {
            page.withLock {
                let result = $0
                $0 = nil
                return result!
            }
        }
    }

    private enum Event: Sendable {
        case command(AuxiliaryCommand)
        case loaded(UUID, AuxiliaryContext, AuxiliaryNavigation?, Result<Prepared, Error>)
    }

    private final class Inbox: Sendable {
        let (signals, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        private let events = Mutex<[Event]>([])

        func post(_ event: Event) {
            events.withLock { $0.append(event) }
            wake.yield()
        }

        func take() -> [Event] {
            events.withLock {
                let batch = $0
                $0 = []
                return batch
            }
        }
    }

    private final class Window {
        let context: AuxiliaryContext
        var page: Page
        var pending: UUID?

        init(_ context: AuxiliaryContext, _ page: Page) {
            self.context = context
            self.page = page
        }
    }

    private let inbox = Inbox()
    private let session: BrowserSession
    private let viewport: CGSize
    private let root: AuxiliaryContext
    private var windows: [Window] = []
    private var loads: [UUID: Task<Void, Never>] = [:]

    private let checkResources: () throws -> Void
    private let checkRetired: (Page) -> Void
    private let timeout: Duration
    package init(
        session: BrowserSession,
        viewport: CGSize,
        timeout: Duration,
        checkResources: @escaping () throws -> Void,
        checkRetired: @escaping (Page) -> Void
    ) {
        self.session = session
        self.timeout = timeout
        self.checkResources = checkResources
        self.checkRetired = checkRetired
        self.viewport = viewport
        root = AuxiliaryContext(allowWithoutActivation: true) { [inbox] command in
            inbox.post(.command(command))
        }
    }

    package func run<T>(
        testDriver: Bool = false,
        load: (BrowserSession, AuxiliaryContext) async throws -> Page,
        report: (Page) -> T?,
        finish: (Page, T?) -> Void
    ) async throws -> T {
        let result: Result<T, Error>
        do {
            let page = try await load(session, root)
            let main = Window(root, page)
            windows.append(main)
            result = .success(try await drive(main, testDriver: testDriver, report: report))
        } catch {
            result = .failure(error)
        }
        for task in loads.values { task.cancel() }
        for task in loads.values { await task.value }
        inbox.wake.finish()
        for event in inbox.take() {
            switch event {
            case .command(.open(let context)): context.close()
            case .loaded(_, _, _, .success(let page)): retire(page.take())
            default: break
            }
        }
        root.close()
        for window in windows {
            if window.context === root {
                finish(window.page, try? result.get())
            } else {
                window.context.close()
                retire(window.page)
            }
        }
        try checkResources()
        return try result.get()
    }

    private func drive<T>(_ main: Window, testDriver: Bool, report: (Page) -> T?) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        var signals = inbox.signals.makeAsyncIterator()
        while .now < deadline {
            try Task.checkCancellation()
            try receive()
            if let result = report(main.page) { return result }
            if testDriver, main.pending == nil, !main.context.isClosed,
                case .performed(let navigation) = try await driveInput(main.page)
            {
                if let navigation { navigate(main, to: navigation) }
                continue
            }
            var next: (window: Window, deadline: ContinuousClock.Instant)?
            var fetching = !loads.isEmpty
            // The app pauses tasks in the outgoing document until a navigation resolves.
            for window in windows where window.pending == nil && !window.context.isClosed {
                let observation = window.page.observeTasks(inbox.wake)
                fetching = fetching || observation.fetching || window.page.hasActiveNativeEventSource
                if let time = observation.deadline, time < (next?.deadline ?? deadline) {
                    next = (window, time)
                }
            }
            if let next, next.deadline <= .now {
                let update = try await next.window.page.runDueTask(session: session)
                if let navigation = update?.navigation {
                    navigate(next.window, to: navigation)
                }
                continue
            }
            guard fetching || next != nil else { break }
            let until = next?.deadline ?? deadline
            let alarm = Task { [inbox] in
                try await Task.sleep(until: until, clock: .continuous)
                inbox.wake.yield()
            }
            defer { alarm.cancel() }
            guard await signals.next() != nil else { throw CancellationError() }
        }
        throw NoCompletion(url: main.page.url)
    }

    private enum DriverStep {
        case idle
        case performed(DocumentNavigation?)
    }

    private enum DriverAction: Decodable {
        case rejected
        case click(x: Double, y: Double, scroll: Double)
        case keys(text: String, arrowDown: Bool)
    }

    /// Run one queued action between document tasks, through the same input path as automation.
    private func driveInput(_ page: Page) async throws -> DriverStep {
        func evaluate(_ expression: String) async throws -> WebJSONValue? {
            let result = try await page.automationEvaluate(
                expression: expression,
                returnByValue: true,
                session: session
            )
            if let error = result.exceptionDetails { throw WebAutomationError.evaluationFailed(error.text) }
            return result.result.value
        }

        func pending() async throws -> DriverAction? {
            let value = try await evaluate("window.test_driver_internal?.pendingAction?.()")
            if value == .bool(false) { return .rejected }
            guard case .string(let payload) = value else { return nil }
            return try JSONDecoder().decode(DriverAction.self, from: Data(payload.utf8))
        }
        guard let action = try await pending() else { return .idle }
        var navigation: DocumentNavigation?
        switch action {
        case .rejected: return .performed(nil)
        case .click(let x, let y, let initialScroll):
            var scroll = initialScroll
            for phase in [AutomationPointerPhase.move, .down, .up] {
                if phase == .down {
                    guard case .click(_, _, let updated) = try await pending() else { return .performed(nil) }
                    scroll = updated
                }
                let update = try await page.automationDispatchPointer(
                    phase: phase,
                    x: x,
                    y: y,
                    button: phase == .move ? "none" : "left",
                    viewport: viewport,
                    scroll: scroll,
                    session: session
                )
                if let request = update?.navigation {
                    navigation = request
                    if phase == .move { break }
                }
            }
        case .keys(let text, let arrowDown):
            do {
                navigation = try await sendKeys(text, arrowDown: arrowDown, on: page)
            } catch is NotEditable {
                _ = try await evaluate("window.test_driver_internal.rejectInput()")
                return .performed(nil)
            }
        }
        _ = try await evaluate("window.test_driver_internal.finishAction()")
        return .performed(navigation)
    }

    private struct NotEditable: Error {}

    private func sendKeys(_ text: String, arrowDown: Bool, on page: Page) async throws -> DocumentNavigation?
    {
        var navigation: DocumentNavigation?
        let target = try await page.automationEvaluate(
            expression: "window.test_driver_internal.inputTarget()",
            session: session
        )
        guard let id = target.result.objectId else {
            throw WebAutomationError.evaluationFailed("Missing input target")
        }
        defer { page.automationReleaseObject(id) }
        guard let field = page.automationNode(forObjectId: id) else {
            throw WebAutomationError.evaluationFailed("Expected an element for keyboard input")
        }
        func eligible() -> Bool {
            guard field.isConnected, !field.isDisabledFormControl else { return false }
            if arrowDown { return field.isDropDownSelect || field.isListBox }
            return field["readonly"] == nil
                && (field.isTextEntryControl || (field.tag == "input" && field.inputType == "number"))
        }
        guard eligible() else {
            throw NotEditable()
        }
        if page.automationFocusedNode !== field {
            navigation = try await page.automationFocus(node: field, session: session)?.navigation
        }
        for character in text {
            if navigation != nil { break }
            try Task.checkCancellation()
            guard eligible(), page.automationFocusedNode === field else {
                throw NotEditable()
            }
            let key = arrowDown ? "ArrowDown" : String(character)
            for kind in [AutomationKeyKind.keyDown, .keyUp] {
                let update = try await page.automationDispatchKey(
                    kind: kind,
                    key: key,
                    code: "",
                    text: kind == .keyDown && !arrowDown ? key : "",
                    windowsVirtualKeyCode: arrowDown ? 40 : 0,
                    session: session
                )
                if let request = update?.navigation { navigation = request }
            }
        }
        return navigation
    }

    private struct NoCompletion: Error {
        let url: URL
    }

    private func receive() throws {
        var failure: Error?
        for event in inbox.take() {
            switch event {
            case .command(.open(let context)):
                if let page = context.takeInitialPage() { windows.append(Window(context, page)) }
            case .command(.navigate(let context, let navigation)):
                guard context.isCurrent(navigation),
                    let window = windows.first(where: { $0.context === context })
                else { continue }
                navigate(
                    window,
                    to: .navigate(navigation.url, replace: navigation.replace),
                    auxiliary: navigation
                )
            case .command(.close(let context)):
                guard let index = windows.firstIndex(where: { $0.context === context }) else { continue }
                let window = windows.remove(at: index)
                if let id = window.pending { loads[id]?.cancel() }
                retire(window.page)
            case .loaded(let id, let context, let auxiliary, let result):
                loads[id] = nil
                guard let window = windows.first(where: { $0.context === context }),
                    window.pending == id, !context.isClosed,
                    auxiliary.map(context.isCurrent) ?? true
                else {
                    if case .success(let page) = result { retire(page.take()) }
                    continue
                }
                window.pending = nil
                switch result {
                case .success(let page):
                    retire(window.page)
                    window.page = page.take()
                case .failure(let error):
                    failure = error
                }
            }
        }
        if let failure { throw failure }
    }

    private func navigate(
        _ window: Window,
        to request: DocumentNavigation,
        auxiliary: AuxiliaryNavigation? = nil
    ) {
        let context = window.context
        let history = window.page.history
        let url: URL
        var source = NavigationSource.initiatedBy(auxiliary?.source ?? window.page.url)
        var form: FormNavigation?
        var entry: NavigationHistory.Entry?
        var restoring = false
        switch request {
        case .navigate(let destination, let replace):
            url = destination
            if replace { entry = history.current }
        case .submit(let submission):
            url = submission.url
            source = .initiatedBy(submission.source)
            form = submission
        case .reload:
            url = window.page.url
            source = .scriptReload
            restoring = true
            entry = history.current
        case .traverse(let target):
            guard history.contains(target), target.url.isWebAddress else { return }
            url = target.url
            entry = target
            restoring = true
        }
        guard url.isWebAddress else { return }
        if let id = window.pending {
            loads[id]?.cancel()
            window.pending = nil
        }
        if auxiliary == nil { context.cancelPendingNavigation() }
        if case .traverse(let target) = request, window.page.traverse(to: target) { return }
        if case .navigate(_, let replace) = request,
            url.fragment != nil || window.page.url.fragment != nil,
            url.hasSameDocumentURL(as: window.page.url)
        {
            window.page.updateFragment(to: url, replace: replace)
            return
        }
        let id = UUID()
        window.pending = id
        loads[id] = Task { [session, viewport, inbox] in
            do {
                let page = try await Page.load(
                    url,
                    source: source,
                    session: session,
                    environment: Page.HostEnvironment(viewport: .init(size: viewport)),
                    options: Page.LoadOptions(
                        history: history,
                        context: context,
                        auxiliary: auxiliary,
                        submission: form,
                        replacing: entry,
                        restoring: restoring
                    )
                )
                inbox.post(.loaded(id, context, auxiliary, .success(Prepared(page))))
            } catch {
                inbox.post(.loaded(id, context, auxiliary, .failure(error)))
            }
        }
    }

    private func retire(_ page: Page) {
        checkRetired(page)
        page.close()
    }
}
