import AppKit
import Automation

@objc(ScriptReloadCommand)
final class ScriptReloadCommand: ScriptCommand {
    override func run() throws -> Any? {
        for target in try tabs() { target.tab.reload() }
        return nil
    }
}

@objc(ScriptGoBackCommand)
final class ScriptGoBackCommand: ScriptCommand {
    override func run() throws -> Any? {
        for target in try tabs() { target.tab.previous() }
        return nil
    }
}

@objc(ScriptGoForwardCommand)
final class ScriptGoForwardCommand: ScriptCommand {
    override func run() throws -> Any? {
        for target in try tabs() { target.tab.next() }
        return nil
    }
}

@objc(ScriptStopCommand)
final class ScriptStopCommand: ScriptCommand {
    override func run() throws -> Any? {
        for target in try tabs() { target.tab.stopLoading() }
        return nil
    }
}

/// `visit "https://…"`: opens an address and answers with the tab once the page has loaded.
@objc(ScriptVisitCommand)
final class ScriptVisitCommand: ScriptCommand {
    override func run() throws -> Any? {
        guard let address = directParameter as? String else {
            throw ScriptFailure("visit needs an address.", number: errAEParamMissed)
        }
        let existing = try tab(in: "Tab")
        let target = try existing ?? ScriptTab(browser.openTab(selected: false, showing: nil))
        do { try target.open(address) } catch {
            if existing == nil { target.tab.close() }
            throw error
        }
        finishLater {
            try await target.loaded()
            return target
        }
        return nil
    }
}

/// `extract email addresses from active tab of window 1`.
@objc(ScriptExtractCommand)
final class ScriptExtractCommand: ScriptCommand {
    override func run() throws -> Any? {
        guard let code = directParameter as? NSNumber,
            let content = PageExtraction.Content(rawValue: code.uint32Value)
        else { throw ScriptFailure("extract needs to know what to extract.", number: errAEParamMissed) }
        let extraction = PageExtraction(
            content: content,
            selector: evaluatedArguments?["Selector"] as? String,
            hasDetails: evaluatedArguments?["Details"] as? Bool ?? false
        )
        let told = try targets().first
        guard
            let target = try tab(in: "Tab") ?? told as? ScriptTab ?? (told as? ChromeWindow)?.scriptActiveTab
                ?? browser.frontWindow?.selectedTab.map(ScriptTab.init)
        else {
            throw ScriptFailure("There is no tab to read.", number: errAENoSuchObject)
        }
        let browser = try browser
        finishLater { extraction.descriptor(for: try await browser.evaluate(extraction.source, in: target)) }
        return nil
    }
}

/// `execute active tab of window 1 javascript "…"`, once the user allows it.
@objc(ScriptExecuteCommand)
final class ScriptExecuteCommand: ScriptCommand {
    override func run() throws -> Any? {
        let tabs = try self.tabs()
        guard let source = evaluatedArguments?["JavaScript"] as? String else {
            throw ScriptFailure("execute needs the javascript to run.", number: errAEParamMissed)
        }
        let browser = try browser
        try browser.requireJavaScriptPermission()
        let timeout = replyTimeout
        finishLater {
            var results: [NSAppleEventDescriptor] = []
            for target in tabs {
                results.append(
                    .script(
                        try await browser.evaluate(source, in: target, timeout: timeout)
                    )
                )
            }
            return results.count == 1 ? results[0] : .list(of: results)
        }
        return nil
    }
}

extension Browser {
    /// Script in a page acts as the user who is signed in there, so controlling the browser is not
    /// permission enough.
    func requireJavaScriptPermission() throws {
        guard !profile.settings.value.allowsJavaScriptFromAppleEvents else { return }
        throw ScriptFailure(
            "Running JavaScript from scripts is turned off. Choose View > Allow JavaScript from Apple Events.",
            number: errAEPrivilegeError
        )
    }

    /// Run script in the page of a tab once it has loaded.
    /// - Parameter timeout: How long to await a promise, during which the page runs nothing else.
    /// - Returns: The value as JSON, or null for undefined.
    func evaluate(
        _ source: String,
        in target: ScriptTab,
        timeout: Duration? = nil
    ) async throws -> JSONValue {
        try await target.loaded()
        guard target.tab.page == nil else { throw ScriptFailure("This tab shows a built-in page.") }
        let pages = BrowserAutomationAdapter(browser: self)
        do {
            let outcome = try await pages.evaluate(
                targetId: target.uniqueID,
                frameId: nil,
                expression: source,
                awaitPromise: true,
                returnByValue: true,
                objectGroup: nil,
                timeout: timeout
            )
            if let exception = outcome.exceptionDetails {
                throw ScriptFailure(exception.text)
            }
            return outcome.result.value ?? outcome.result.unserializableValue.map(JSONValue.string) ?? .null
        } catch let error as AutomationError {
            throw ScriptFailure(error.message)
        }
    }
}
