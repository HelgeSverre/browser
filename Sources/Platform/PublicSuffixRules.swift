extension PublicSuffixRules {
    package static func isPublicSuffix(_ domain: String) -> Bool {
        publicSuffix(for: domain) == domain.lowercased()
    }

    package static func registrableDomain(for host: String) -> String? {
        split(host)?.registrableDomain
    }

    package static func publicSuffix(for host: String) -> String? {
        split(host)?.publicSuffix
    }

    /// Every request asks for both, so they are found in one pass from the last label to the first.
    /// The registrable domain is nil for a host that is itself a public suffix.
    package static func split(_ host: String) -> (publicSuffix: String, registrableDomain: String?)? {
        guard !isIPAddress(host) else { return nil }
        var name = host.lowercased()
        if name.hasPrefix(".") || name.hasSuffix(".") || name.contains("..") {
            name = name.split(separator: ".").joined(separator: ".")
        }
        guard !name.isEmpty else { return nil }

        var labels: [String.Index] = [name.startIndex]
        for index in name.utf8.indices where name.utf8[index] == UInt8(ascii: ".") {
            labels.append(name.utf8.index(after: index))
        }
        var suffix = labels.count - 1  // The prevailing rule is '*'.
        for label in labels.indices.reversed() {
            let candidate = String(name[labels[label]...])
            if exact.contains(candidate) { suffix = min(suffix, label) }
            if label > 0, wildcard.contains(candidate) { suffix = min(suffix, label - 1) }
            if exception.contains(candidate) {
                suffix = label + 1
                break
            }
        }
        return (
            String(name[labels[suffix]...]),
            suffix > 0 ? String(name[labels[suffix - 1]...]) : nil
        )
    }

    package static func isIPAddress(_ host: String) -> Bool {
        if host.utf8.contains(UInt8(ascii: ":")) { return true }
        // Nearly every host ends in a letter, which settles it.
        guard let last = host.utf8.last, last >= UInt8(ascii: "0"), last <= UInt8(ascii: "9") else {
            return false
        }
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4 && components.allSatisfy { UInt8($0) != nil }
    }
}
