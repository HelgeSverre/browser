import Foundation

/// The contents of a directory on a file server. The body of a directory's response is its JSON.
package struct FileListing: Codable, Equatable, Sendable {
    package static let mediaType = "application/file-listing"

    package struct Entry: Codable, Equatable, Sendable {
        package enum Kind: String, Codable, Sendable {
            case file, directory, link
            /// A device, a socket or anything else that holds no bytes to read.
            case other
        }

        /// The name in the server's encoding, which neither protocol guarantees.
        package let name: Data
        package let kind: Kind
        /// The path that a link names, in the same encoding.
        package var target: Data?
        package var size: Int64?
        package var modified: FileTime?
        package var created: FileTime?
        /// The permission bits of Unix. They say little about this account, whose groups are not known.
        package var mode: UInt16?
        /// Names if the server sends them, else numbers.
        package var owner: String?
        package var group: String?
        /// The same for every name of one file, and different for two files of one listing.
        package var identity: Data?
        package var access: FileAccess

        package init(
            name: Data,
            kind: Kind,
            target: Data? = nil,
            size: Int64? = nil,
            modified: FileTime? = nil,
            created: FileTime? = nil,
            mode: UInt16? = nil,
            owner: String? = nil,
            group: String? = nil,
            identity: Data? = nil,
            access: FileAccess = .unknown
        ) {
            self.name = name
            self.kind = kind
            self.target = target
            self.size = size
            self.modified = modified
            self.created = created
            self.mode = mode
            self.owner = owner
            self.group = group
            self.identity = identity
            self.access = access
        }

        var isSelfOrParent: Bool { name.elementsEqual(".".utf8) || name.elementsEqual("..".utf8) }
    }

    package let place: FilePlace?
    package let path: Data
    package let entries: [Entry]
    /// What the account may do in the directory itself.
    package let access: FileAccess
    /// Available space on the volume or server share, in bytes, when known.
    package let freeSpace: Int64?
    /// When this directory was read.
    package let readAt: Date

    package init(
        _ entries: [Entry],
        access: FileAccess = .unknown,
        place: FilePlace? = nil,
        path: Data = Data(),
        freeSpace: Int64? = nil,
        readAt: Date = Date(timeIntervalSince1970: 0)
    ) {
        self.place = place
        self.path = path
        self.entries = entries.filter { !$0.isSelfOrParent }
        self.access = access
        self.freeSpace = freeSpace
        self.readAt = readAt
    }

    package init?(body: Data) {
        guard let listing = try? JSONDecoder().decode(Self.self, from: body) else { return nil }
        self = listing
    }

    package var body: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// Returns a copy of this listing with place, resolved path, free space, and read timestamp filled in.
    package func enriched(
        place: FilePlace?,
        path: Data,
        freeSpace: Int64?,
        readAt: Date
    ) -> FileListing {
        FileListing(
            entries,
            access: access,
            place: place,
            path: path,
            freeSpace: freeSpace,
            readAt: readAt
        )
    }
}

/// When a file was changed or created.
package enum FileTime: Codable, Hashable, Sendable {
    /// Exact to the second or better.
    case instant(Date)
    /// The server's words. A plain FTP listing leaves out the time zone, and often the year.
    case text(String)

    /// For people to read. An instant is shown in UTC.
    package var text: String {
        switch self {
        case .text(let text): text
        case .instant(let date):
            date.formatted(
                .verbatim(
                    "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                    locale: Locale(identifier: "en_US_POSIX"),
                    timeZone: .gmt,
                    calendar: Self.calendar
                )
            )
        }
    }

    private static let calendar = Calendar(identifier: .gregorian)

    /// YYYYMMDDHHMMSS in UTC, perhaps with a fraction (RFC 3659 §2.3).
    init?(digits: String) {
        let digits = digits.prefix(14)
        guard digits.count == 14, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        var rest = digits
        func next(_ count: Int) -> Int? {
            defer { rest = rest.dropFirst(count) }
            return Int(rest.prefix(count))
        }
        let parts = DateComponents(
            timeZone: .gmt,
            year: next(4),
            month: next(2),
            day: next(2),
            hour: next(2),
            minute: next(2),
            second: next(2)
        )
        guard let date = Self.calendar.date(from: parts) else { return nil }
        self = .instant(date)
    }
}

// MARK: FTP

extension FileListing {
    /// The machine-readable form of RFC 3659 §7: facts, a space and the name.
    init(facts data: Data) {
        var access = FileAccess.unknown
        var entries: [Entry] = []
        for line in Self.lines(data) {
            guard let (type, entry) = Self.entry(facts: line) else { continue }
            switch type {
            case "cdir": access = entry.access
            case "pdir": break
            default: entries.append(entry)
            }
        }
        self.init(entries, access: access)
    }

    /// Parses a single-item `MLST` reply body (RFC 3659 §7.2): a leading fact line indented by a space.
    static func entry(mlstReply text: String, fallbackName: Data) -> Entry? {
        for rawLine in text.split(separator: "\n") {
            let trimmedLine = rawLine.last == "\r" ? rawLine.dropLast() : rawLine[...]
            guard trimmedLine.first == " " else { continue }
            let factLine = Data(trimmedLine.dropFirst().utf8)
            guard var (_, entry) = Self.entry(facts: factLine) else { continue }
            if !fallbackName.isEmpty {
                let slash = UInt8(ascii: "/")
                let trimmed =
                    fallbackName.last == slash && fallbackName.count > 1
                    ? Data(fallbackName.dropLast()) : fallbackName
                let baseName =
                    trimmed.lastIndex(of: slash).map { Data(trimmed[trimmed.index(after: $0)...]) }
                    ?? trimmed
                if entry.name.contains(slash) || entry.name.isEmpty {
                    entry = Entry(
                        name: baseName,
                        kind: entry.kind,
                        target: entry.target,
                        size: entry.size,
                        modified: entry.modified,
                        created: entry.created,
                        mode: entry.mode,
                        owner: entry.owner,
                        group: entry.group,
                        identity: entry.identity,
                        access: entry.access
                    )
                }
            }
            return entry
        }
        return nil
    }

    private static func entry(facts line: Data) -> (type: String, Entry)? {
        guard let space = line.firstIndex(of: UInt8(ascii: " ")) else { return nil }
        var facts: [String: Data] = [:]
        for fact in line[..<space].split(separator: UInt8(ascii: ";")) {
            guard let equals = fact.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let name = String(decoding: fact[..<equals], as: UTF8.self).lowercased()
            let value = fact[fact.index(after: equals)...]
            // An empty Perm fact reports no rights. An absent one leaves them unknown.
            if !value.isEmpty || name == "perm" { facts[name] = Data(value) }
        }
        func text(_ names: String...) -> String? {
            names.lazy.compactMap { facts[$0] }.first.map { String(decoding: $0, as: UTF8.self) }
        }
        let type = text("type")?.lowercased() ?? "file"
        let kind: Entry.Kind =
            switch type {
            case "file": .file
            case "dir", "cdir", "pdir": .directory
            // `OS.unix=slink:target` or `OS.unix=symlink`, which no RFC defines.
            case _ where type.hasPrefix("os.unix=slink") || type.hasPrefix("os.unix=symlink"): .link
            case _ where type.hasPrefix("os."): .other
            default: .file
            }
        let target = facts["type"].flatMap { value in
            value.firstIndex(of: UInt8(ascii: ":")).map { Data(value[value.index(after: $0)...]) }
        }
        let entry = Entry(
            name: Data(line[line.index(after: space)...]),
            kind: kind,
            target: kind == .link && target?.isEmpty == false ? target : nil,
            size: text("size").flatMap(Int64.init),
            modified: text("modify").flatMap(FileTime.init(digits:)),
            created: text("create").flatMap(FileTime.init(digits:)),
            mode: text("unix.mode").flatMap { UInt16($0, radix: 8) }.map { $0 & 0o7777 },
            owner: text("unix.ownername", "unix.owner", "unix.uid"),
            group: text("unix.groupname", "unix.group", "unix.gid"),
            identity: facts["unique"],
            access: text("perm").map { FileAccess(permissions: $0, of: kind) } ?? .unknown
        )
        return (type, entry)
    }

    /// The reply to LIST. RFC 959 leaves its form open. Almost every server writes what `ls -l` does, and
    /// others what `dir` does. A line in neither form is left out.
    init(text data: Data) {
        self.init(Self.lines(data).compactMap { Self.entry(unix: $0) ?? Self.entry(dos: $0) })
    }

    /// `drwxr-xr-x 2 owner group 4096 Jan 31 12:00 name`, where the group may be missing.
    static func entry(unix line: Data) -> Entry? {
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
            switch first {
            case UInt8(ascii: "-"): .file
            case UInt8(ascii: "d"): .directory
            case UInt8(ascii: "l"): .link
            default: .other
            }
        var target: Data?
        if kind == .link, let arrow = name.range(of: Data(" -> ".utf8)) {
            target = Data(name[arrow.upperBound...])
            name = Data(name[..<arrow.lowerBound])
        }
        // A device has two numbers in place of the size.
        let owners = texts[2..<month - 1].filter { !$0.hasSuffix(",") }
        return Entry(
            name: name,
            kind: kind,
            target: target,
            size: kind == .file ? Int64(texts[month - 1]) : nil,
            modified: .text(texts[month...month + 2].joined(separator: " ")),
            mode: mode(texts[0]),
            owner: owners.first,
            group: owners.count > 1 ? owners.dropFirst().joined(separator: " ") : nil
        )
    }

    /// The bits of `drwxr-sr-t`, whose first letter is the kind.
    private static func mode(_ text: String) -> UInt16? {
        let letters = Array(text.utf8.dropFirst().prefix(9))
        guard letters.count == 9 else { return nil }
        var mode: UInt16 = 0
        for (index, letter) in letters.enumerated() {
            let bit: UInt16 = 0o400 >> index
            // The set-user, set-group and sticky bits share the place of the execute bits.
            let special: UInt16 = index % 3 == 2 ? 0o4000 >> (index / 3) : 0
            switch letter {
            case UInt8(ascii: "-"): break
            case UInt8(ascii: "s"), UInt8(ascii: "t"): mode |= bit | special
            case UInt8(ascii: "S"), UInt8(ascii: "T"): mode |= special
            default: mode |= bit
            }
        }
        return mode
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
            modified: .text(texts[0] + " " + texts[1])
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
