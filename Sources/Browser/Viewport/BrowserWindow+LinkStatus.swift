import AppKit

extension BrowserWindow {
    /// Shows the address of the link under the pointer in `tab`'s document while the tab is selected.
    func showLinkAddresses(of tab: BrowserTab) {
        tab.viewport.onLinkHover = { [weak self, weak tab] hover in
            guard let self, let tab, tab === selectedTab, tab.page == nil else { return }
            guard let hover, let area = linkStatus.pill.superview else {
                linkStatus.withdraw()
                return
            }
            linkStatus.show(hover.url, pointer: area.convert(hover.point, from: tab.viewport))
        }
    }
}
