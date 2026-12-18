import Foundation
import JavaScript

/// A document's import maps outlive individual module graphs. Only the
/// resolver is retained by import.meta, never the records or their realm.
final class ModuleResolver {
    private enum Address {
        case blocked
        case url(URLRecord)
    }

    private typealias Specifiers = [JSString: Address]
    private var imports: Specifiers = [:]
    private var scopes: [String: Specifiers] = [:]
    private var integrity: [String: String] = [:]

    private struct Resolution: Hashable {
        let referrer: String
        let name: JSString
        let allowsPrefix: Bool

        func matches(_ key: JSString, in scope: String?) -> Bool {
            if let scope, referrer != scope && !(scope.hasSuffix("/") && referrer.hasPrefix(scope)) {
                return false
            }
            return name == key
                || (allowsPrefix && key.text.hasSuffix("/") && name.text.utf8.starts(with: key.text.utf8))
        }
    }

    // Workers don't take import maps and need no history of resolved specifiers.
    private var resolved: Set<Resolution>?

    init(document: Bool = false) {
        if document { resolved = [] }
    }

    private static func urlLike(_ input: String, base: URLRecord?) -> URLRecord? {
        if input.hasPrefix("/") || input.hasPrefix("./") || input.hasPrefix("../") {
            return URLRecord.parse(input, base: base)
        }
        return URLRecord.parse(input)
    }

    func merge(_ value: JSValue, base: URLRecord) throws {
        func entries(_ value: JSValue) throws -> [(JSString, JSValue)] {
            guard let entries = value.jsonObjectEntries else {
                throw JSError.type("Expected an object in import map")
            }
            return entries
        }

        func specifiers(_ value: JSValue, scope: String? = nil) throws -> Specifiers {
            var map: Specifiers = [:]
            for (name, target) in try entries(value) where !name.text.isEmpty {
                let key = Self.urlLike(name.text, base: base).map { JSString($0.href) } ?? name
                guard resolved?.contains(where: { $0.matches(key, in: scope) }) != true else { continue }
                guard case .string(let path) = target,
                    let address = Self.urlLike(path.text, base: base),
                    !key.text.hasSuffix("/") || address.href.hasSuffix("/")
                else {
                    // An invalid target shadows less specific matches and URL fallback.
                    map[key] = .blocked
                    continue
                }
                map[key] = .url(address)
            }
            return map
        }

        // Validate all sections before changing any of the document's mappings.
        var newImports: Specifiers = [:]
        var newScopes: [String: Specifiers] = [:]
        var newIntegrity: [String: String] = [:]
        for (key, section) in try entries(value) {
            switch key {
            case "imports":
                newImports = try specifiers(section)
            case "scopes":
                for (prefix, scope) in try entries(section) {
                    guard let url = URLRecord.parse(prefix.text, base: base) else { continue }
                    newScopes[url.href] = try specifiers(scope, scope: url.href)
                }
            case "integrity":
                for (key, metadata) in try entries(section) {
                    guard case .string(let hash) = metadata,
                        let address = Self.urlLike(key.text, base: base)
                    else { continue }
                    newIntegrity[address.href] = hash.text
                }
            default: break
            }
        }
        imports.merge(newImports) { existing, _ in existing }
        for (prefix, scope) in newScopes {
            scopes[prefix, default: [:]].merge(scope) { existing, _ in existing }
        }
        integrity.merge(newIntegrity) { existing, _ in existing }
    }

    func integrityMetadata(for url: URL) -> String {
        integrity[url.absoluteString] ?? ""
    }

    /// Both scopes and specifier keys prefer exact matches, then increasingly
    /// short slash-terminated prefixes. A scope miss can fall through to its parent.
    private func match<T>(
        _ input: String,
        prefixes: Bool = true,
        lookup: (String, String) throws -> T?
    ) rethrows -> T? {
        if let result = try lookup(input, "") { return result }
        guard prefixes else { return nil }
        let bytes = input.utf8
        for slash in bytes.indices.reversed() where bytes[slash] == 47 {
            let split = bytes.index(after: slash)
            guard split != bytes.endIndex else { continue }
            if let result = try lookup(
                String(decoding: bytes[..<split], as: UTF8.self),
                String(decoding: bytes[split...], as: UTF8.self)
            ) {
                return result
            }
        }
        return nil
    }

    func resolve(_ specifier: String, relativeTo base: URL) throws -> URL {
        let referrer = URLRecord.parse(base.absoluteString)
        let url = Self.urlLike(specifier, base: referrer)
        let name = url?.href ?? specifier
        let source = referrer?.href ?? base.absoluteString
        let prefixes = url?.special ?? true

        func lookup(_ map: Specifiers) throws -> String? {
            guard !map.isEmpty else { return nil }
            return try match(name, prefixes: prefixes) { key, suffix in
                guard let address = map[JSString(key)] else { return nil }
                guard case .url(let target) = address else {
                    throw JSError.type("Blocked module specifier")
                }
                if suffix.isEmpty { return target.href }
                guard let result = URLRecord.parse(suffix, base: target), result.href.hasPrefix(target.href)
                else { throw JSError.type("Module specifier escapes its mapped prefix") }
                return result.href
            }
        }

        let scoped: String? =
            try scopes.isEmpty
            ? nil
            : match(source) { prefix, _ in
                guard let map = scopes[prefix] else { return nil }
                return try lookup(map)
            }
        guard let address = try scoped ?? lookup(imports) ?? url?.href, let result = URL(string: address)
        else { throw JSError.type("Unresolved module specifier") }
        resolved?.insert(Resolution(referrer: source, name: JSString(name), allowsPrefix: prefixes))
        return result
    }
}
