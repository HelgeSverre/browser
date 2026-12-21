import Foundation
import Testing

@testable import Networking

@Suite("User agent identity")
struct UserAgentIdentityTests {
    @Test func unbundledToolsExposeTheProductVersionConsistently() {
        let identity = UserAgentIdentity.current
        let version = String(decoding: PackageResources.VERSION, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(identity.userAgent == "Browser/\(version) (macOS)")
        #expect(identity.uaFullVersion == version)
        #expect(identity.headers[.uaFullVersion] == "\"\(version)\"")
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #expect(identity.platformVersion == "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        #expect(["arm", "x86"].contains(identity.architecture))
        #expect(identity.headers[.uaArch] == "\"\(identity.architecture)\"")
        #expect(identity.headers[.uaPlatformVersion] == "\"\(identity.platformVersion)\"")
        #expect(identity.headers[.uaBitness] == "\"64\"")
        #expect(identity.headers[.uaPlatform] == "\"macOS\"")
        #expect(identity.headers[.uaMobile] == "?0")
        #expect(identity.headers[.uaWoW64] == "?0")
        #expect(identity.headers[.uaModel] == "\"\"")
        #expect(identity.headers[.uaFormFactors] == "\"Desktop\"")
    }

    @Test(arguments: ["7.2.9", "99.0.1"])
    func brandedBuildsUseConsistentVersionLists(_ version: String) throws {
        let identity = UserAgentIdentity(appVersion: version)
        let major = String(version.prefix { $0 != "." })
        let patch = UserAgentIdentity(appVersion: major + ".4.3")
        #expect(identity.userAgent == "Browser/\(version) (macOS)")
        #expect(identity.uaFullVersion == version)
        #expect(identity.brands == patch.brands)
        #expect(identity.brands.map(\.brand) == identity.fullVersionList.map(\.brand))
        for (list, field, expected) in [
            (identity.brands, ClientHint.ua, major),
            (identity.fullVersionList, ClientHint.uaFullVersionList, version),
        ] {
            let product = try #require(list.first { $0.brand == "Browser" })
            #expect(product.version == expected)
            let extra = try #require(list.first { $0.brand != product.brand })
            #expect(extra.version != expected)
            #expect(extra.version.split(separator: ".").count == expected.split(separator: ".").count)
            #expect(extra.brand.utf8.count <= 20)
            #expect(extra.brand.first?.isLetter == true && extra.brand.last?.isLetter == true)
            #expect(extra.brand.contains { " ()-./:;=?_".contains($0) })
            let serialized = list.map { "\"\($0.brand)\";v=\"\($0.version)\"" }.joined(separator: ", ")
            #expect(identity.headers[field] == serialized)
        }
    }
}
