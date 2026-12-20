import AppKit

extension BrowserWindow {
    static let videoCommands = [
        MenuCommand(
            menu: .view,
            title: "Full Screen Video",
            action: #selector(fullscreenVideo(_:)),
            isEnabled: { $0.selectedTab?.viewport.canEnterFullscreenVideo == true }
        ),
        .separator(in: .view),
    ]

    @objc func fullscreenVideo(_ sender: Any?) {
        selectedTab?.viewport.enterFullscreenVideo()
    }
}
