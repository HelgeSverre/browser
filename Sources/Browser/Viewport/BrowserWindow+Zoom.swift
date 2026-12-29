import AppKit
import Interface
import Layout

extension BrowserWindow {
    static let zoomRange = 50...300
    private static let zoomStep = 10

    static let zoomCommands = [
        MenuCommand(
            menu: .view,
            title: "Zoom In",
            action: #selector(zoomPageIn(_:)),
            key: "+",
            isEnabled: { $0.canZoom(by: zoomStep) }
        ),
        MenuCommand(
            menu: .view,
            title: "Zoom In",
            action: #selector(zoomPageIn(_:)),
            key: "=",
            isHiddenAlternate: true
        ),
        MenuCommand(
            menu: .view,
            title: "Zoom Out",
            action: #selector(zoomPageOut(_:)),
            key: "-",
            isEnabled: { $0.canZoom(by: -zoomStep) }
        ),
        MenuCommand(
            menu: .view,
            title: "Actual Size",
            action: #selector(resetPageZoom(_:)),
            key: "0",
            isEnabled: { $0.zoomableViewport != nil || $0.selectedTerminalPage != nil }
        ),
    ]

    private var zoomableViewport: Viewport? {
        guard let tab = selectedTab, tab.page == nil, tab.current != nil else { return nil }
        return tab.viewport
    }

    private func canZoom(by delta: Int) -> Bool {
        if let terminal = selectedTerminalPage {
            return terminal.canZoom(by: delta > 0 ? 1 : -1)
        }
        guard let viewport = zoomableViewport else { return false }
        return Self.zoomRange.contains(viewport.zoom.percent + delta)
    }

    private func zoom(by delta: Int) {
        if let terminal = selectedTerminalPage {
            terminal.zoom(by: delta > 0 ? 1 : -1)
            return
        }
        guard let viewport = zoomableViewport, canZoom(by: delta) else { return }
        viewport.zoom = PageZoom(percent: viewport.zoom.percent + delta)
    }

    @objc func zoomPageIn(_ sender: Any?) { zoom(by: Self.zoomStep) }
    @objc func zoomPageOut(_ sender: Any?) { zoom(by: -Self.zoomStep) }
    @objc func resetPageZoom(_ sender: Any?) {
        if let terminal = selectedTerminalPage {
            terminal.resetZoom()
        } else {
            zoomableViewport?.zoom = PageZoom()
        }
    }

    func addZoomMenu(to menu: NSMenu) {
        let item = menu.addItem(withTitle: "Zoom", action: nil, keyEquivalent: "")
        item.setAccessibilityIdentifier("zoom")
        guard let viewport = zoomableViewport else { return }
        let submenu = NSMenu(title: item.title)
        item.submenu = submenu
        let control = submenu.addItem(withTitle: "Page zoom", action: nil, keyEquivalent: "")
        control.view = zoomControl(for: viewport, in: item)
        submenu.addItem(.separator())
        for command in Self.zoomCommands where !command.isHiddenAlternate {
            submenu.addItem(withTitle: command.title, action: command.action, keyEquivalent: command.key)
                .target = self
        }
    }

    private func zoomControl(for viewport: Viewport, in item: NSMenuItem) -> NSView {
        let percent = viewport.zoom.percent
        item.title = "Zoom \(percent)%"
        let slider = Slider(
            label: "Page zoom",
            value: Double(percent),
            in: Double(Self.zoomRange.lowerBound)...Double(Self.zoomRange.upperBound),
            step: Double(Self.zoomStep)
        )
        let label = Label("Page zoom \(Self.zoomRange.upperBound)%", style: .label, tone: .secondary)
        let group = ThemeRoot()
        group.adopt(toolbar.interfaceTheme)
        group.addSubview(slider)
        group.addSubview(label)
        group.setAccessibilityElement(true)
        group.setAccessibilityRole(.group)
        group.setAccessibilityLabel("Zoom")
        group.setAccessibilityIdentifier("page-zoom")
        slider.setAccessibilityIdentifier("page-zoom.slider")
        label.setAccessibilityElement(false)
        group.setAccessibilityChildren([slider])
        slider.frame = NSRect(origin: NSPoint(x: Space.x12, y: Space.x8), size: slider.intrinsicContentSize)
        let x = slider.frame.maxX + Space.x14
        let width = label.textWidth + Space.x4
        group.setFrameSize(NSSize(width: x + width + Space.x12, height: slider.frame.maxY + Space.x8))
        label.place(textX: x, width: width, parentHeight: group.bounds.height)
        label.text = "Page zoom \(percent)%"
        slider.onChange = { [weak viewport, weak item] value in
            let next = Int(value)
            viewport?.zoom = PageZoom(percent: next)
            item?.title = "Zoom \(next)%"
            label.text = "Page zoom \(next)%"
            KitMenu.refresh(item?.menu, from: viewport)
        }
        return group
    }
}
