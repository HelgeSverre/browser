import AppKit
import Interface
import Layout
import Web

extension BrowserWindow {
    /// Shows the address of the link under the pointer in `tab`'s document while the tab is selected.
    func showLinkAddresses(of tab: BrowserTab) {
        tab.viewport.onLinkHover = { [weak self, weak tab] hover in
            guard let self, let tab, tab === selectedTab, tab.page == nil else { return }
            guard let hover, let url = tab.destination(of: hover.href), let area = linkStatus.pill.superview
            else {
                linkStatus.withdraw()
                return
            }
            linkStatus.show(url, pointer: area.convert(hover.point, from: tab.viewport))
        }
    }
}
