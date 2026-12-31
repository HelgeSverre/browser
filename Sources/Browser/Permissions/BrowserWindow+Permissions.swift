import AppKit
import Interface

extension BrowserWindow {
    static let permissionCommands = [
        .separator(in: .view),
        MenuCommand(
            menu: .view,
            title: "Site Settings…",
            action: #selector(showSiteSettings(_:)),
            key: "",
            isEnabled: { $0.selectedTab?.site != nil }
        ),
    ]

    func configurePermissions() {
        address.site.onPress = { [weak self] in self?.toggleSiteSettings() }
        address.onChip = { [weak self] in self?.openChip(at: $0) }
        permissionPanel.onClose = { [weak self] in self?.refreshPermissionControls() }
        permissionPanel.onForgetPicker = { [weak self] in
            self?.forgetLeftoverPicker()
            self?.refreshPermissionControls()
        }
        leftoverPickerObservation = NotificationCenter.default.addObserver(
            forName: BrowserDisplayPickerBroker.leftOpenChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.leftoverPickerChanged() }
        }
    }

    /// The macOS picker was left open by a request that ended, or the user closed it.
    func leftoverPickerChanged() {
        if !isPickerLeftOpen() { permissionPanel.leftoverPickerClosed() }
        refreshPermissionControls()
    }

    private func chips(for tab: BrowserTab) -> [PermissionCopy.Chip] {
        PermissionCopy.chips(
            for: tab.permissions,
            site: tab.site,
            shared: tab.sharedSurfaces,
            pickerLeftOpen: isPickerLeftOpen()
        )
    }

    @objc func showSiteSettings(_ sender: Any?) {
        guard let tab = shown, tab.site != nil else { return }
        permissionPanel.showSite(of: tab, under: address)
        refreshPermissionControls()
    }

    private func toggleSiteSettings() {
        // The press that closed the panel must not open it again.
        if permissionPanel.wasClosed(by: NSApp.currentEvent) { return }
        showSiteSettings(nil)
    }

    private func openChip(at index: Int) {
        guard let tab = shown, !permissionPanel.wasClosed(by: NSApp.currentEvent) else { return }
        let chips = self.chips(for: tab)
        guard chips.indices.contains(index) else {
            let shown = serverChips(for: tab)
            if shown.indices.contains(index - chips.count) { open(shown[index - chips.count], of: tab) }
            return
        }
        switch chips[index].target {
        case .site: permissionPanel.showSite(of: tab, under: address)
        case .leftoverPicker: permissionPanel.showLeftoverPicker(of: tab, under: address)
        case .request(let id):
            guard let request = tab.permissions.pending.first(where: { $0.id == id }) else { return }
            permissionPanel.show(request, of: tab, under: address)
        }
        refreshPermissionControls()
    }

    /// The permissions of `tab` changed: a request arrived or was answered, capture started or ended,
    /// or a remembered answer was edited.
    func permissionsChanged(in tab: BrowserTab) {
        guard tab === shown else { return }
        permissionPanel.refresh()
        refreshPermissionControls()
        presentWaitingRequest()
    }

    /// Brings the address field's site button and chips in line with the tab in front.
    func refreshPermissionControls() {
        guard let tab = shown else {
            address.showsSite = false
            address.leadingIcon = .search
            address.setChips([])
            return
        }
        address.showsSite = tab.site != nil
        address.leadingIcon = tab.folder?.chromeIcon ?? .search
        let chips = self.chips(for: tab)
        address.setChips(
            chips.map { ($0.icons, $0.title, $0.tone) }
                + serverChips(for: tab).map { ([$0.icon], $0.title, .quiet) }
        )
        for (chip, view) in zip(chips, address.chips) {
            switch (chip.target, permissionPanel.subject) {
            case (.site, .site), (.leftoverPicker, .leftoverPicker): view.isOn = true
            case (.request(let id), .request(let shown)): view.isOn = id == shown
            default: view.isOn = false
            }
        }
        address.site.isOn = if case .site = permissionPanel.subject { true } else { false }
    }

    /// Opens the first request that may interrupt, unless a popover is already open. A quiet request
    /// waits behind its chip.
    func presentWaitingRequest() {
        guard let tab = shown, !permissionPanel.isShown, window?.isVisible == true,
            let request = tab.permissions.pending.first(where: { !$0.isQuiet })
        else { return }
        permissionPanel.show(request, of: tab, under: address)
        refreshPermissionControls()
    }
}
