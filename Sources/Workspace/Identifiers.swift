import Foundation

/// Identifies one tab for its whole life, including moves between windows and across relaunches.
///
/// Encodes as a bare UUID string so saved sessions stay short and diff-stable.
public struct TabID: Hashable, Codable, Sendable {
    public let raw: UUID

    /// A new identifier, or the one previously stored as `raw`.
    public init(raw: UUID = UUID()) {
        self.raw = raw
    }

    public init(from decoder: any Decoder) throws {
        raw = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

/// Identifies one tab group within a strip.
///
/// Encodes as a bare UUID string so saved sessions stay short and diff-stable.
public struct GroupID: Hashable, Codable, Sendable {
    public let raw: UUID

    /// A new identifier, or the one previously stored as `raw`.
    public init(raw: UUID = UUID()) {
        self.raw = raw
    }

    public init(from decoder: any Decoder) throws {
        raw = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}
