/// A built-in search engine suggestion offered in settings.
public struct SearchPreset: Hashable, Sendable {
    public let name: String
    /// Short host shown beside the name in the preset list.
    public let host: String
    public let template: String

    public init(name: String, host: String, template: String) {
        self.name = name
        self.host = host
        self.template = template
    }

    /// Curated search engine templates shown as suggestions, starting with the default.
    public static let defaults: [SearchPreset] = [
        SearchPreset(name: "Brave", host: "search.brave.com", template: Settings.defaultSearchTemplate),
        SearchPreset(name: "Kagi", host: "kagi.com", template: "https://kagi.com/search?q=%s"),
        SearchPreset(name: "DuckDuckGo", host: "duckduckgo.com", template: "https://duckduckgo.com/?q=%s"),
        SearchPreset(name: "Google", host: "google.com", template: "https://www.google.com/search?q=%s"),
        SearchPreset(name: "Bing", host: "bing.com", template: "https://www.bing.com/search?q=%s"),
        SearchPreset(name: "Yep", host: "yep.com", template: "https://yep.com/web?q=%s"),
        SearchPreset(
            name: "Yahoo",
            host: "search.yahoo.com",
            template: "https://search.yahoo.com/search?p=%s"
        ),
        SearchPreset(
            name: "Perplexity",
            host: "perplexity.ai",
            template: "https://www.perplexity.ai/search?q=%s"
        ),
        SearchPreset(name: "Qwant", host: "qwant.com", template: "https://www.qwant.com/?q=%s"),
        SearchPreset(
            name: "Marginalia",
            host: "marginalia-search.com",
            template: "https://marginalia-search.com/search?query=%s"
        ),
    ]

    /// The index of the preset matching a saved template, or `nil` for a custom or cleared address.
    public static func matchIndex(for template: String?) -> Int? {
        guard let template else { return nil }
        return defaults.firstIndex { $0.template == template }
    }
}
