import AppKit
import Interface
import Web

extension BrowserWindow {
    static let findCommands = [
        MenuCommand(
            menu: .go,
            title: "Find in Page",
            action: #selector(findInPage(_:)),
            key: "f",
            isEnabled: { $0.canFindInPage }
        ),
        MenuCommand(
            menu: .edit,
            title: "Find Next",
            action: #selector(findNextMatch(_:)),
            key: "g",
            isEnabled: {
                $0.selectedTerminalPage?.canFindNext == true || $0.chrome?.findBar?.next.isEnabled == true
            }
        ),
        MenuCommand(
            menu: .edit,
            title: "Find Previous",
            action: #selector(findPreviousMatch(_:)),
            key: "g",
            modifiers: [.command, .shift],
            isEnabled: {
                $0.selectedTerminalPage?.canFindPrevious == true
                    || $0.chrome?.findBar?.previous.isEnabled == true
            }
        ),
    ]

    private var canFindInPage: Bool {
        guard let tab = selectedTab else { return false }
        if tab.folder != nil || selectedTerminalPage != nil { return true }
        return tab.page == nil && tab.current != nil && tab.load != .loading
    }

    @objc func findInPage(_ sender: Any?) {
        if let terminal = selectedTerminalPage {
            terminal.openFind()
            return
        }
        guard canFindInPage, let tab = selectedTab, let chrome else { return }
        if tab.folder != nil {
            focusFolderSearch(for: tab)
            return
        }
        if chrome.findBar == nil {
            chrome.findBar = FindBar(viewport: tab.viewport) { [weak self] in
                self?.dismissFindBar()
                self?.window?.makeFirstResponder(self?.selectedTab?.viewport)
            }
        }
        chrome.findBar?.field.editor.selectText(nil)
    }

    @objc func findNextMatch(_ sender: Any?) {
        if let terminal = selectedTerminalPage {
            terminal.findNext()
            return
        }
        chrome?.findBar?.move(by: 1)
    }

    @objc func findPreviousMatch(_ sender: Any?) {
        if let terminal = selectedTerminalPage {
            terminal.findPrevious()
            return
        }
        chrome?.findBar?.move(by: -1)
    }

    func dismissFindBar() {
        shownTerminalPage?.dismissFind()
        guard let bar = chrome?.findBar else { return }
        bar.dismiss()
        chrome?.findBar = nil
    }
}
