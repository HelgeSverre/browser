import AppKit
import Testing

@testable import Browser

/// Cocoa connects the dictionary to the code by name at run time, so a misspelled name fails only
/// when a script uses it.
@MainActor
@Suite("The scripting dictionary matches the code")
struct ScriptingDefinitionTests {
    private let definition: XMLDocument

    init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        definition = try XMLDocument(contentsOf: root.appending(path: "Tools/Browser.sdef"))
    }

    private func elements(_ path: String, in node: XMLNode? = nil) throws -> [XMLElement] {
        try (node ?? definition).nodes(forXPath: path).compactMap { $0 as? XMLElement }
    }

    private func name(_ attribute: String, of element: XMLElement) throws -> String {
        try #require(element.attribute(forName: attribute)?.stringValue)
    }

    @Test func everyCommandHasAClass() throws {
        let commands = try elements("//command/cocoa")
        #expect(!commands.isEmpty)
        for command in commands {
            let name = try name("class", of: command)
            #expect(NSClassFromString(name) is NSScriptCommand.Type, "\(name)")
        }
    }

    @Test func everyPropertyElementAndHandlerExists() throws {
        for definition in try elements("//class") {
            let className = try name("class", of: try #require(try elements("cocoa", in: definition).first))
            let type = try #require(NSClassFromString(className) as? NSObject.Type, "\(className)")
            func responds(to selector: String) -> Bool {
                type.instancesRespond(to: Selector(selector))
                    || type == NSApplication.self && Browser.instancesRespond(to: Selector(selector))
            }
            for member in try elements("property | element", in: definition) {
                // Without a key of its own a member uses its name, or an element its type in the plural.
                let cocoa = try elements("cocoa", in: member).first
                let key =
                    try cocoa.map { try name("key", of: $0) }
                    ?? (member.name == "property" ? name("name", of: member) : name("type", of: member) + "s")
                let capitalized = key.prefix(1).uppercased() + key.dropFirst()
                // Cocoa answers for the application's name and version itself.
                if type == NSApplication.self, ["name", "version"].contains(key) { continue }
                #expect(responds(to: key) || responds(to: "is" + capitalized), "\(className).\(key)")
                if member.name == "property", member.attribute(forName: "access")?.stringValue != "r" {
                    let setter = "set" + (key.hasPrefix("is") ? String(key.dropFirst(2)) : capitalized)
                    #expect(
                        responds(to: setter + ":") || responds(to: "set" + capitalized + ":"),
                        "\(className).\(key) is not writable"
                    )
                }
            }
            for handler in try elements("responds-to/cocoa", in: definition) {
                let method = try name("method", of: handler)
                #expect(responds(to: method), "\(className).\(method)")
            }
        }
    }

    @Test func everyKindOfPageContentHasItsCode() throws {
        let codes = try elements("//enumeration[@name='page content']/enumerator").map {
            try name("code", of: $0)
        }
        let kinds = PageExtraction.Content.allCases.map { NSFileTypeForHFSTypeCode($0.rawValue) ?? "" }
        #expect(Set(kinds) == Set(codes.map { "'\($0)'" }))
    }
}
