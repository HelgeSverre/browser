import ContentBlocking
import Foundation

/// A filter list that Settings offers.
struct CatalogueList: Equatable, Sendable {
    /// Where Settings shows the list.
    enum Section: Sendable { case adsAndTrackers, consentPopups }

    let id: String
    let title: String
    let about: String
    let url: URL
    let isOnByDefault: Bool
    let section: Section
    let trust: FilterList.Trust

    init(
        _ id: String,
        _ title: String,
        _ about: String,
        _ address: String,
        isOnByDefault: Bool = true,
        section: Section = .adsAndTrackers
    ) {
        self.id = id
        self.title = title
        self.about = about
        url = URL(string: address)!
        self.isOnByDefault = isOnByDefault
        self.section = section
        trust =
            switch section {
            // A scriptlet can click a button or write a cookie, and so accept tracking for the reader.
            case .consentPopups: .none
            // The scriptlet syntax and its trusted part are defined by the authors of these lists.
            case .adsAndTrackers: address.hasPrefix(Self.uBlock) ? .full : .scriptlets
            }
    }

    private static let uBlock = "https://ublockorigin.github.io/uAssetsCDN/filters/"

    /// The addresses are the ones their authors ask programs to use. The rules themselves are downloaded
    /// and never come with the browser.
    static let standard = lists(for: Locale.preferredLanguages)

    /// A regional list starts on for users who read a language of its region.
    static func lists(for languages: [String]) -> [CatalogueList] {
        let codes = languages.compactMap { Locale.Language(identifier: $0).languageCode?.identifier }
        let readsNordicSites = !nordicLanguages.isDisjoint(with: codes)
        return [
            CatalogueList("easylist", "EasyList", "Ads", "https://easylist.to/easylist/easylist.txt"),
            CatalogueList(
                "easyprivacy",
                "EasyPrivacy",
                "Trackers",
                "https://easylist.to/easylist/easyprivacy.txt"
            ),
            CatalogueList("ublock-filters", "uBlock filters", "Ads", uBlock + "filters.min.txt"),
            CatalogueList(
                "ublock-privacy",
                "uBlock filters: Privacy",
                "Trackers",
                uBlock + "privacy.min.txt"
            ),
            CatalogueList(
                "ublock-badware",
                "uBlock filters: Badware risks",
                "Harmful sites",
                uBlock + "badware.min.txt"
            ),
            CatalogueList(
                "ublock-unbreak",
                "uBlock filters: Unbreak",
                "Repairs sites that other lists break",
                uBlock + "unbreak.min.txt"
            ),
            CatalogueList(
                "ublock-quick-fixes",
                "uBlock filters: Quick fixes",
                "Urgent repairs",
                uBlock + "quick-fixes.min.txt"
            ),
            CatalogueList(
                "easylist-cookie",
                "EasyList Cookie",
                "Cookie notices",
                "https://secure.fanboy.co.nz/fanboy-cookiemonster.txt",
                isOnByDefault: false,
                section: .consentPopups
            ),
            CatalogueList(
                "consent-walls",
                "Browser – Consent and accept-or-pay walls",
                "Hides full-window popups that ask you to accept tracking or pay. It never accepts for you",
                "https://raw.githubusercontent.com/HelgeSverre/browser-filter-lists/main/consent-walls.txt",
                isOnByDefault: false,
                section: .consentPopups
            ),
            CatalogueList(
                "peter-lowe",
                "Peter Lowe’s list",
                "Ad and tracking servers",
                "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext",
                isOnByDefault: false
            ),
            CatalogueList(
                "nordic",
                "Dandelion Sprout’s Nordic filters",
                "Ads on Nordic sites",
                "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt",
                isOnByDefault: readsNordicSites
            ),
        ]
    }

    /// The list covers Norway, Denmark, Iceland, the Faroe Islands, Greenland and Sami sites.
    private static let nordicLanguages: Set = ["nb", "nn", "no", "da", "is", "fo", "kl", "se"]
}
