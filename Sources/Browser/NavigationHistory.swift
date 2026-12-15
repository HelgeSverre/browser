import Foundation

/// A navigation commits only once, after any load-time redirects have finished.
struct NavigationHistory {
    struct Entry: Equatable {
        let index: Int
        let url: URL
    }

    private var urls: [URL] = []
    private var index = -1

    var current: Entry? { entry(at: index) }
    var previous: Entry? { entry(at: index - 1) }
    var next: Entry? { entry(at: index + 1) }

    private func entry(at position: Int) -> Entry? {
        urls.indices.contains(position) ? Entry(index: position, url: urls[position]) : nil
    }

    mutating func commit(_ finalURL: URL, replacing target: Entry? = nil) {
        if let target, target == entry(at: target.index) {
            index = target.index
            urls[index] = finalURL
        } else {
            urls.removeSubrange((index + 1)...)
            urls.append(finalURL)
            index += 1
        }
    }
}
