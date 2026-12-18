import Foundation

// Decode only the parts of Webref's WebIDL2 AST used for JavaScript property exposure.
// Fragments and jsNames omit information such as partial and mixin member provenance.
struct WebIDLDocument: Decodable {
    struct Spec: Decodable {
        let url: String
    }

    struct Parsed: Decodable {
        let idlNames: [String: Definition]
        let idlExtendedNames: [String: [Definition]]
    }

    struct Definition: Decodable {
        let type: String
        let inheritance: String?
        let includes: String?
        let members: [Member]?
        let extAttrs: Attributes
        let href: String?
    }

    struct Member: Decodable {
        let type: String
        let special: String?
        let name: String?
        let readonly: Bool?
        let extAttrs: Attributes
        let href: String?
        let arguments: [Argument]?
        let idlType: TypeShape?

        struct Argument: Decodable {
            let idlType: TypeShape
        }

        // An iterable's idlType is an array. A getter's first argument has a scalar
        // type for indexed or named properties. Other types can include unions.
        struct TypeShape: Decodable {
            let count: Int?
            let scalar: String?

            init(from decoder: Decoder) throws {
                if let types = try? decoder.unkeyedContainer() {
                    count = types.count
                    scalar = nil
                } else {
                    enum Key: CodingKey { case idlType }
                    let type = try decoder.container(keyedBy: Key.self)
                    scalar = try? type.decode(String.self, forKey: .idlType)
                    count = nil
                }
            }
        }
    }

    struct Attributes: Decodable {
        private var values: [String: [String]] = [:]

        init(from decoder: Decoder) throws {
            enum Key: CodingKey { case name, rhs, type, value }
            struct Identifier: Decodable { let value: String }
            var attributes = try decoder.unkeyedContainer()
            while !attributes.isAtEnd {
                let attribute = try attributes.nestedContainer(keyedBy: Key.self)
                let name = try attribute.decode(String.self, forKey: .name)
                guard attribute.contains(.rhs), try !attribute.decodeNil(forKey: .rhs) else {
                    values[name] = []
                    continue
                }
                let rhs = try attribute.nestedContainer(keyedBy: Key.self, forKey: .rhs)
                switch try rhs.decode(String.self, forKey: .type) {
                case "*": values[name] = ["*"]
                case "identifier":
                    values[name, default: []].append(try rhs.decode(String.self, forKey: .value))
                case "identifier-list":
                    values[name, default: []].append(
                        contentsOf: try rhs.decode([Identifier].self, forKey: .value).map(\.value)
                    )
                default: break
                }
            }
        }

        subscript(name: String) -> [String]? { values[name] }

        var gates: Set<String> {
            Set(values.keys).intersection(["SecureContext", "CrossOriginIsolated"])
        }
    }

    let spec: Spec
    let idlparsed: Parsed
}
