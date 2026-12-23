import Foundation

/// The contents of a directory on a file server. The body of a directory's response is its JSON.
package struct FileListing: Codable, Equatable, Sendable {
    package static let mediaType = "application/file-listing"

    package struct Entry: Codable, Equatable, Sendable {
        package enum Kind: String, Codable, Sendable { case file, directory, link }

        /// The name in the server's encoding, which neither protocol guarantees.
        package let name: Data
        package let kind: Kind
        package var size: Int64?
        /// The time of the last change as it is shown. A plain FTP listing leaves its format to the server.
        package var modified: String?

        package init(name: Data, kind: Kind, size: Int64? = nil, modified: String? = nil) {
            self.name = name
            self.kind = kind
            self.size = size
            self.modified = modified
        }

        var isSelfOrParent: Bool { name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) }
    }

    package let entries: [Entry]

    package init(_ entries: [Entry]) { self.entries = entries.filter { !$0.isSelfOrParent } }

    package init?(body: Data) {
        guard let listing = try? JSONDecoder().decode(Self.self, from: body) else { return nil }
        self = listing
    }

    var body: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func time(_ date: Date) -> String {
        date.formatted(
            .verbatim(
                "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                locale: Locale(identifier: "en_US_POSIX"),
                timeZone: .gmt,
                calendar: Calendar(identifier: .gregorian)
            )
        )
    }
}

// MARK: FTP

extension FileListing {
    /// The machine-readable form of RFC 3659 §7: facts, a space and the name.
    init(facts data: Data) {
        self.init(Self.lines(data).compactMap(Self.entry(facts:)))
    }

    private static func entry(facts line: Data) -> Entry? {
        guard let space = line.firstIndex(of: UInt8(ascii: " ")) else { return nil }
        var facts: [String: String] = [:]
        for fact in String(decoding: line[..<space], as: UTF8.self).split(separator: ";") {
            let parts = fact.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { facts[parts[0].lowercased()] = String(parts[1]) }
        }
        let type = facts["type"]?.lowercased() ?? "file"
        guard type != "cdir", type != "pdir" else { return nil }
        return Entry(
            name: Data(line[line.index(after: space)...]),
            kind: type == "dir" ? .directory : type.hasPrefix("os.unix=s") ? .link : .file,
            size: facts["size"].flatMap(Int64.init),
            // YYYYMMDDHHMMSS in UTC, perhaps with a fraction.
            modified: facts["modify"].flatMap { time in
                let digits = Array(time.prefix(12))
                guard digits.count == 12, digits.allSatisfy(\.isNumber) else { return nil }
                return "\(String(digits[0..<4]))-\(String(digits[4..<6]))-\(String(digits[6..<8])) "
                    + "\(String(digits[8..<10])):\(String(digits[10..<12]))"
            }
        )
    }

    /// The reply to LIST. RFC 959 leaves its form open. Almost every server writes what `ls -l` does, and
    /// others what `dir` does. A line in neither form is left out.
    init(text data: Data) {
        self.init(Self.lines(data).compactMap { Self.entry(unix: $0) ?? Self.entry(dos: $0) })
    }

    /// `drwxr-xr-x 2 owner group 4096 Jan 31 12:00 name`, where the group may be missing.
    private static func entry(unix line: Data) -> Entry? {
        guard let first = line.first, "-dlbcps".utf8.contains(first), line.count > 10 else { return nil }
        let fields = fields(line)
        let texts = fields.prefix(9).map { String(decoding: line[$0], as: UTF8.self) }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard
            let month = texts.indices.first(where: {
                $0 >= 3 && months.contains(texts[$0].lowercased()) && Int64(texts[$0 - 1]) != nil
                    && $0 + 2 < texts.count && Int(texts[$0 + 1]) != nil
            }), fields.count > month + 3
        else { return nil }
        // One space separates the name, which may start with more.
        var name = Data(line[line.index(after: fields[month + 2].upperBound)...])
        let kind: Entry.Kind =
            first == UInt8(ascii: "d") ? .directory : first == UInt8(ascii: "l") ? .link : .file
        if kind == .link, let arrow = name.range(of: Data(" -> ".utf8)) {
            name = Data(name[..<arrow.lowerBound])
        }
        return Entry(
            name: name,
            kind: kind,
            size: kind == .file ? Int64(texts[month - 1]) : nil,
            modified: texts[month...month + 2].joined(separator: " ")
        )
    }

    /// `01-31-26  12:00PM  <DIR>  name`, with a size in place of `<DIR>` for a file.
    private static func entry(dos line: Data) -> Entry? {
        let fields = fields(line)
        guard fields.count >= 4, line.first.map({ (0x30...0x39).contains($0) }) == true else { return nil }
        let texts = fields.prefix(3).map { String(decoding: line[$0], as: UTF8.self) }
        let size = Int64(texts[2])
        guard size != nil || texts[2] == "<DIR>" else { return nil }
        return Entry(
            name: Data(line[fields[3].lowerBound...]),
            kind: size == nil ? .directory : .file,
            size: size,
            modified: texts[0] + " " + texts[1]
        )
    }

    private static func fields(_ line: Data) -> [Range<Data.Index>] {
        line.split(separator: UInt8(ascii: " ")).map { $0.startIndex..<$0.endIndex }
    }

    private static func lines(_ data: Data) -> [Data] {
        data.split(separator: UInt8(ascii: "\n")).map {
            Data($0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0)
        }
    }
}
