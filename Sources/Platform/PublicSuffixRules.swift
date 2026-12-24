extension PublicSuffixRules {
    package static func isPublicSuffix(_ domain: String) -> Bool {
        publicSuffix(for: domain) == domain.lowercased()
    }

    package static func registrableDomain(for host: String) -> String? {
        guard !isIPAddress(host), let suffix = publicSuffix(for: host) else { return nil }
        let labels = host.split(separator: ".")
        let suffixLabels = suffix.split(separator: ".").count
        guard labels.count > suffixLabels else { return nil }
        return labels.suffix(suffixLabels + 1).joined(separator: ".")
    }

    package static func publicSuffix(for host: String) -> String? {
        let labels = host.lowercased().split(separator: ".")
        guard !labels.isEmpty, !isIPAddress(host) else { return nil }

        for index in labels.indices {
            let candidate = labels[index...].joined(separator: ".")
            if exception.contains(candidate) {
                return labels[(index + 1)...].joined(separator: ".")
            }
        }

        var ruleLength = 1  // The prevailing rule is '*'.
        for index in labels.indices {
            let candidate = labels[index...].joined(separator: ".")
            if exact.contains(candidate) {
                ruleLength = max(ruleLength, labels.distance(from: index, to: labels.endIndex))
            }
            if index != labels.startIndex, wildcard.contains(candidate) {
                ruleLength = max(ruleLength, labels.distance(from: index, to: labels.endIndex) + 1)
            }
        }
        return labels.suffix(ruleLength).joined(separator: ".")
    }

    package static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4 && components.allSatisfy { UInt8($0) != nil }
    }
}
