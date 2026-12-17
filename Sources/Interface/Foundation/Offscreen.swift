import AppKit

/// Renders kit views without showing them, for the gallery's images and for probes.
@MainActor
public enum Offscreen {
    /// Hosts `view` in a borderless window that is never ordered front and returns its picture at
    /// one pixel per point, in sRGB. The view keeps its frame size.
    public static func bitmap(of view: NSView) -> NSBitmapImageRep? {
        let size = view.frame.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        host.wantsLayer = true
        window.contentView = host
        let formerParent = view.superview
        let formerOrigin = view.frame.origin
        view.setFrameOrigin(.zero)
        host.addSubview(view)
        defer {
            view.removeFromSuperview()
            view.setFrameOrigin(formerOrigin)
            formerParent?.addSubview(view)
            window.contentView = nil
        }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard
            let device = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width.rounded(.up)),
                pixelsHigh: Int(size.height.rounded(.up)),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ),
            let bitmap = device.retagging(with: .sRGB)
        else { return nil }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }
}

extension NSBitmapImageRep {
    /// The colour of the pixel at a point measured from the top left corner.
    public func rgba(x: Int, y: Int) -> RGBA? {
        guard x >= 0, y >= 0, x < pixelsWide, y < pixelsHigh, let color = colorAt(x: x, y: y) else {
            return nil
        }
        func channel(_ value: CGFloat) -> Int { Int((value * 255).rounded()) }
        return RGBA(
            red: channel(color.redComponent),
            green: channel(color.greenComponent),
            blue: channel(color.blueComponent),
            alpha: Double(color.alphaComponent)
        )
    }
}
