import Foundation

/// The stored form of every profile file: `{"value": …, "version": N}`.
struct Envelope<Value> {
    var version: Int
    var value: Value
}

extension Envelope: Encodable where Value: Encodable {}
extension Envelope: Decodable where Value: Decodable {}

/// The files of a profile directory.
final class ProfileFiles {
    /// Sorted keys and ISO 8601 dates, so equal values give identical bytes.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// The file contents for `value` at `version`, ending in a newline.
    static func encode<Value: Encodable>(_ value: Value, version: Int) throws -> Data {
        var data = try encoder().encode(Envelope(version: version, value: value))
        data.append(0x0A)
        return data
    }
}
