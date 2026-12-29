import AppKit

extension BrowserWindow {
    /// Shows the address of the link under the pointer in `tab`'s document while the tab's page is on
    /// screen: the selected tab, or the other page of its split, at the bottom of its own pane.
    func showLinkAddresses(of tab: BrowserTab) {
        tab.viewport.onLinkHover = { [weak self, weak tab] hover in
            guard let self, let tab, tab === shown || tab === companion, tab.page == nil else { return }
            guard let hover, let area = linkStatus.pill.superview else {
                linkStatus.withdraw()
                return
            }
            linkStatus.region = pages.panes == nil ? nil : pages.frame(for: tab.id).intersection(pages.bounds)
            linkStatus.show(hover.url, pointer: area.convert(hover.point, from: tab.viewport))
        }
    }
}
