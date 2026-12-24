import AppKit

extension BrowserWindow {
    static let adBlockerCommands = [
        MenuCommand(
            menu: .view,
            title: "Block Ads on This Site",
            action: #selector(toggleAdBlocking(_:)),
            key: "e",
            modifiers: [.command, .shift]
        )
    ]

    /// Checked while ads are blocked, with the number of requests stopped on the page.
    func validateAdBlocking(_ item: NSMenuItem) -> Bool {
        let title = "Block Ads on This Site"
        guard adBlocker.isOn, let tab = shown, tab.page == nil, let site = adBlocker.site(of: tab.current)
        else {
            item.title = title
            item.state = .off
            return false
        }
        let isBlocking = adBlocker.blocks(on: site)
        let count = tab.blockedRequests?.total ?? 0
        item.title = isBlocking && count > 0 ? "\(title) (\(count) Blocked)" : title
        item.state = isBlocking ? .on : .off
        return true
    }

    @objc func toggleAdBlocking(_ sender: Any?) {
        guard adBlocker.isOn, let tab = shown, tab.page == nil, let site = adBlocker.site(of: tab.current)
        else {
            return
        }
        adBlocker.setBlocks(!adBlocker.blocks(on: site), on: site)
        tab.reload()
    }
}
