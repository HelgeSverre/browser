import AppKit

/// Only pages visited by this browser instance can supply a mark. Opening a folder
/// or typing in the address field never makes a network request.
@MainActor
final class PageIcons {
    private let images = NSCache<NSString, NSImage>()

    init() {
        images.countLimit = 256
    }

    static func key(_ url: URL) -> String {
        String(url.absoluteString.prefix { $0 != "#" })
    }

    subscript(url: URL) -> NSImage? {
        get { images.object(forKey: Self.key(url) as NSString) }
        set {
            if let newValue {
                images.setObject(newValue, forKey: Self.key(url) as NSString)
            } else {
                images.removeObject(forKey: Self.key(url) as NSString)
            }
        }
    }
}
