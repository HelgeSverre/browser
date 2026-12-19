import Darwin
import Foundation

/// One identity for requests, windows and workers. Hint selection and
/// permission checks belong to the caller.
package struct UserAgentIdentity: Sendable {
    package struct BrandVersion: Equatable, Sendable {
        package let brand: String
        package let version: String
    }

    private static let brand = "Browser"
    private static let embeddedVersion = String(decoding: PackageResources.VERSION, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)

    package static let current: UserAgentIdentity = {
        let bundle = Bundle.main
        let version =
            bundle.object(forInfoDictionaryKey: "CFBundleName") as? String == brand
            ? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String : nil
        return UserAgentIdentity(appVersion: version)
    }()

    package let userAgent: String
    package let brands: [BrandVersion]
    package let mobile = false
    package let platform = "macOS"
    package let architecture = platformArchitecture()
    package let bitness = String(Int.bitWidth)
    package let formFactors = ["Desktop"]
    package let fullVersionList: [BrandVersion]
    package let model = ""
    package let platformVersion: String
    package let uaFullVersion: String
    package let wow64 = false
    package let headers: [ClientHint: String]

    init(appVersion: String?) {
        // Standalone tools keep the unversioned legacy user agent. Embedding
        // VERSION also keeps the hints available when a tool is relocated.
        let product = appVersion.map { "\(Self.brand)/\($0)" } ?? Self.brand
        userAgent = "\(product) (\(platform))"
        uaFullVersion = appVersion ?? Self.embeddedVersion
        let os = ProcessInfo.processInfo.operatingSystemVersion
        platformVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        (brands, fullVersionList) = Self.brandLists(version: uaFullVersion)

        let values: [ClientHint: String?] = [
            .ua: StructuredField.versionedList(brands.map { ($0.brand, $0.version) }),
            .uaMobile: StructuredField.boolean(mobile),
            .uaPlatform: StructuredField.string(platform),
            .uaFullVersion: StructuredField.string(uaFullVersion),
            .uaFullVersionList: StructuredField.versionedList(fullVersionList.map { ($0.brand, $0.version) }),
            .uaPlatformVersion: StructuredField.string(platformVersion),
            .uaArch: StructuredField.string(architecture),
            .uaBitness: StructuredField.string(bitness),
            .uaModel: StructuredField.string(model),
            .uaWoW64: StructuredField.boolean(wow64),
            .uaFormFactors: StructuredField.stringList(formFactors),
        ]
        headers = values.compactMapValues { $0 }
    }

    // UA Client Hints §4.1.2–3. Seed the GREASE separators and ordering
    // with the significant version so they don't vary by user or request.
    private static func brandLists(version: String) -> ([BrandVersion], [BrandVersion]) {
        let major = String(version.prefix { $0 != "." })
        let seed = major.utf8.reduce(UInt(0)) { ($0 &* 31) &+ UInt($1) }
        let separators = Array(" ()-./:;=?_")
        let count = UInt(separators.count)
        let first = separators[Int(seed % count)]
        let second = separators[Int(seed / count % count)]
        let arbitrary = "Not\(first)A\(second)Brand"
        let otherMajor = String((major.first?.wholeNumberValue ?? 0) % 9 + 1) + major.dropFirst()
        let otherFull = otherMajor + String(repeating: ".0", count: version.count { $0 == "." })

        func list(_ actual: String, _ other: String) -> [BrandVersion] {
            let product = BrandVersion(brand: brand, version: actual)
            let extra = BrandVersion(brand: arbitrary, version: other)
            return seed.isMultiple(of: 2) ? [product, extra] : [extra, product]
        }
        return (list(major, otherMajor), list(version, otherFull))
    }

    private static func platformArchitecture() -> String {
        #if arch(arm64)
            return "arm"
        #elseif arch(x86_64)
            // The platform architecture remains Arm under Rosetta.
            var translated: Int32 = 0
            var size = MemoryLayout.size(ofValue: translated)
            if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 {
                return "arm"
            }
            return "x86"
        #else
            return ""
        #endif
    }
}
