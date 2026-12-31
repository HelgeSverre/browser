import AVFoundation
import AppKit
import Interface
import Profile
import Web

/// The window's permission popover. It shows one waiting request of the tab in front, or that tab's
/// site panel, under the address field.
///
/// A request stays in its tab's queue until the user answers it. Escape or a press outside refuses it;
/// the popover closing for any other reason, such as a tab switch or another app coming forward,
/// leaves it waiting behind its chip.
@MainActor
final class PermissionPanel {
    enum Subject: Equatable {
        case request(TabPermissions.Request.ID)
        case site(String)
        /// The macOS picker that an ended request left open.
        case leftoverPicker
    }

    private(set) var subject: Subject?
    /// Called after the popover closed, so the window can update the chip that opened it.
    var onClose: () -> Void = {}
    /// Called when the user dismisses the notice about a macOS picker left open.
    var onForgetPicker: () -> Void = {}

    private weak var tab: BrowserTab?
    private weak var anchor: NSView?
    private var panel: PopoverPanel?
    private(set) var prompt: PermissionPrompt?
    private var rows: [PermissionCopy.Row] = []
    private var devices: [SiteCapability: [AVCaptureDevice]] = [:]
    private var choice = 0
    private var preview: CapturePreview?

    var isShown: Bool { panel?.isShown == true }

    /// Whether the popover closed on the event being handled, so the control that toggles it stays off.
    func wasClosed(by event: NSEvent?) -> Bool { panel?.wasClosed(by: event) == true }

    func show(_ request: TabPermissions.Request, of tab: BrowserTab, under anchor: NSView) {
        close()
        self.tab = tab
        subject = .request(request.id)
        if case .choice(_, let selected) = request.kind { choice = selected }
        present(model(for: request), named: "Permission request", under: anchor)
        panel?.staysOpenWithoutKey = Self.staysBesidePicker(request)
        if case .surface = request.kind {
            // The checkbox of a request to share turns the computer's sound on for what is picked next.
            prompt?.onRememberChange = { [weak self] isOn in
                guard let self, let request = self.shownRequest else { return }
                self.tab?.permissions.shareAudio(isOn, with: request)
            }
        }
    }

    /// The macOS picker takes keyboard focus when it opens. The prompt that names the site stays
    /// beside it, so the user sees who asks while choosing.
    private static func staysBesidePicker(_ request: TabPermissions.Request) -> Bool {
        if case .surface(.choosing) = request.kind { true } else { false }
    }

    func showSite(of tab: BrowserTab, under anchor: NSView) {
        guard let site = tab.site else { return }
        close()
        self.tab = tab
        subject = .site(site)
        present(siteModel(for: site, in: tab), named: "Site settings", under: anchor)
    }

    /// Says that the macOS picker is still open and how to close it.
    func showLeftoverPicker(of tab: BrowserTab, under anchor: NSView) {
        close()
        self.tab = tab
        subject = .leftoverPicker
        present(PermissionCopy.leftoverPicker(), named: "macOS picker", under: anchor)
    }

    /// The picker that was left open closed.
    func leftoverPickerClosed() {
        if subject == .leftoverPicker { close() }
    }

    /// Brings the popover in line with the tab after its permissions changed.
    func refresh() {
        guard let tab, let subject, isShown else { return }
        switch subject {
        case .leftoverPicker: break
        case .request(let id):
            guard let request = tab.permissions.pending.first(where: { $0.id == id }) else { return close() }
            // A request to share changes while it waits: macOS may refuse, and the sound may change.
            if case .surface = request.kind {
                prompt?.model = model(for: request)
                panel?.staysOpenWithoutKey = Self.staysBesidePicker(request)
                fit()
            }
        case .site(let site):
            guard tab.site == site else { return close() }
            prompt?.model = siteModel(for: site, in: tab)
            fit()
        }
    }

    /// Closes the popover and leaves a request it showed waiting.
    func close() {
        guard let panel else { return }
        self.panel = nil
        subject = nil
        preview?.stop()
        preview = nil
        panel.onDismissal = nil
        panel.dismiss()
        onClose()
    }

    private func present(_ model: PermissionPromptModel, named label: String, under anchor: NSView) {
        let prompt = PermissionPrompt(model)
        prompt.onAction = { [weak self] in self?.perform($0) }
        prompt.onDeviceChange = { [weak self] in self?.pickDevice($0, at: $1) }
        prompt.onPermissionChange = { [weak self] in self?.pickAnswer($0, at: $1) }
        prompt.onChoiceChange = { [weak self] in self?.choice = $0 }
        let panel = PopoverPanel(content: prompt, mode: .interactive, kind: .popover)
        panel.label = label
        panel.automationIdentifier = "permission-prompt"
        // Return presses the focused control, so the keyboard never starts on a button that allows.
        panel.initialFirstResponder = prompt.firstKeyView
        panel.onDismissal = { [weak self] reason in self?.dismissed(reason) }
        self.prompt = prompt
        self.panel = panel
        self.anchor = anchor
        startPreview()
        panel.show(relativeTo: anchor, gap: Space.x8)
    }

    private func fit() {
        guard let panel, let anchor, panel.isShown else { return }
        prompt?.needsLayout = true
        panel.show(relativeTo: anchor, gap: Space.x8)
    }

    private func dismissed(_ reason: PopoverDismissal) {
        let request = shownRequest
        let tab = tab
        panel = nil
        subject = nil
        preview?.stop()
        preview = nil
        if let request, reason == .escape || reason == .outsidePress {
            // While the macOS picker is open the request is cancelled there. Closing this prompt
            // leaves it waiting: a press elsewhere may be the user reaching for the window to share.
            if case .surface(.choosing) = request.kind { return onClose() }
            tab?.permissions.dismiss(request)
        }
        onClose()
    }

    private var shownRequest: TabPermissions.Request? {
        guard case .request(let id) = subject else { return nil }
        return tab?.permissions.pending.first { $0.id == id }
    }

    // MARK: - Models

    private func model(for request: TabPermissions.Request) -> PermissionPromptModel {
        guard let tab else { return PermissionPromptModel(icon: .sliders, tone: .quiet, title: "") }
        var choices: [SiteCapability: (names: [String], selected: Int)] = [:]
        var withheld: [SiteCapability] = []
        devices = [:]
        if case .answer = request.kind {
            for capability in request.capabilities {
                guard let kind = Self.kind(of: capability) else { continue }
                let status = BrowserMediaCapture.systemAuthorization(for: kind)
                if status == .denied || status == .restricted { withheld.append(capability) }
                let connected = BrowserMediaCapture.connectedDevices(for: kind)
                devices[capability] = connected
                let preferred = tab.permissions.preferredDevice(for: capability)
                choices[capability] = (
                    connected.map(\.localizedName),
                    connected.firstIndex { $0.uniqueID == preferred } ?? 0
                )
            }
        }
        return PermissionCopy.prompt(for: request, devices: choices, withheld: withheld, sound: tab.sound)
    }

    private func siteModel(for site: String, in tab: BrowserTab) -> PermissionPromptModel {
        rows = PermissionCopy.rows(for: site, in: tab.permissions)
        return PermissionCopy.sitePanel(
            for: site,
            live: tab.permissions.live.map(\.capability),
            refused: tab.permissions.refused(for: site),
            shared: tab.sharedSurfaces,
            canChangeShared: tab.canChangeShared,
            sound: tab.sound,
            rows: rows
        )
    }

    private static func kind(of capability: SiteCapability) -> ScriptMediaCaptureKind? {
        switch capability {
        case .camera: .video
        case .microphone: .audio
        default: nil
        }
    }

    // MARK: - Actions

    private func perform(_ action: String) {
        guard let tab else { return }
        let request = shownRequest
        let remember = prompt?.isRemembering == true
        let choice = choice
        // Each running capture has its own button, so ending a share leaves the call's devices on.
        if action == "stop" {
            tab.stopCapture([.camera, .microphone])
            return
        }
        if action == "stop-sharing" {
            tab.stopCapture([.screen])
            return
        }
        if action == "change-share" {
            // The macOS picker opens. The share goes on until the user picks something else.
            tab.changeShared()
            return
        }
        // Answering shows the next waiting request at once, so this one has to be gone first.
        close()
        switch action {
        case "allow":
            if let request { tab.permissions.answer(request, allow: true, remember: remember) }
        case "deny":
            guard let request else { break }
            if case .choice = request.kind {
                tab.permissions.dismiss(request)
            } else {
                tab.permissions.answer(request, allow: false, remember: remember)
            }
        case "use":
            if let request { tab.permissions.choose(choice, for: request) }
        case "forget-picker": onForgetPicker()
        case "not-now":
            if let request { tab.permissions.dismiss(request) }
        case "retry":
            // The request shows again as soon as the picker reopens.
            if let request { tab.permissions.retry(request) }
        case "open-system-settings":
            // The request keeps waiting behind its chip while the user is in System Settings.
            let capabilities = request?.capabilities ?? []
            let pane =
                capabilities.contains(.screen)
                ? "Privacy_ScreenCapture"
                : capabilities.contains(.camera) ? "Privacy_Camera" : "Privacy_Microphone"
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        default: break
        }
    }

    private func pickDevice(_ identifier: String, at index: Int) {
        guard let capability = SiteCapability(rawValue: identifier),
            let device = devices[capability].flatMap({ $0.indices.contains(index) ? $0[index] : nil })
        else { return }
        tab?.permissions.prefer(device: device.uniqueID, for: capability)
        startPreview()
    }

    private func pickAnswer(_ identifier: String, at index: Int) {
        guard let tab, case .site(let site) = subject,
            let row = rows.first(where: { $0.capability.rawValue == identifier }),
            row.options.indices.contains(index)
        else { return }
        switch row.options[index].standing {
        case .ask: tab.permissions.set(nil, for: row.capability, origin: site)
        case .allowed: tab.permissions.set(.allow, for: row.capability, origin: site)
        case .blocked:
            tab.permissions.set(.block, for: row.capability, origin: site)
            // Blocking a capability that runs now ends it.
            tab.stopCapture([row.capability])
        case .allowedThisVisit, .blockedThisVisit: break
        }
    }

    // MARK: - Preview

    /// Shows the chosen camera and the microphone's level. macOS must already let the browser use the
    /// device: opening it earlier would put the macOS prompt before the site's.
    private func startPreview() {
        preview?.stop()
        preview = nil
        guard let prompt, let tab, case .request = subject else { return }
        let shown = Set(prompt.model.devices.map(\.identifier))
        func device(_ capability: SiteCapability, _ kind: ScriptMediaCaptureKind) -> AVCaptureDevice? {
            guard shown.contains(capability.rawValue),
                BrowserMediaCapture.systemAuthorization(for: kind) == .authorized,
                let connected = devices[capability], !connected.isEmpty
            else { return nil }
            let preferred = tab.permissions.preferredDevice(for: capability)
            return connected.first { $0.uniqueID == preferred } ?? connected[0]
        }
        let camera = device(.camera, .video)
        let microphone = device(.microphone, .audio)
        guard camera != nil || microphone != nil else {
            prompt.previewView = nil
            return
        }
        let preview = CapturePreview(camera: camera, microphone: microphone) { [weak prompt] level in
            prompt?.setLevel(level, forDevice: SiteCapability.microphone.rawValue)
        }
        prompt.previewView = camera == nil ? nil : preview.view
        self.preview = preview
    }
}
