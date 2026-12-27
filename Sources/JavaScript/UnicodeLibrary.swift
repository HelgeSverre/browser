import Foundation

/// The Unicode library that macOS ships as `libicucore`. It carries the CLDR data behind
/// ECMA-402, which Foundation exposes only in part.
enum UnicodeLibrary {
    typealias Status = Int32
    typealias Handle = OpaquePointer
    typealias Units = UnsafeMutablePointer<UInt16>
    typealias ConstantUnits = UnsafePointer<UInt16>
    typealias Name = UnsafePointer<CChar>
    typealias StatusPointer = UnsafeMutablePointer<Status>
    typealias Close = @convention(c) (Handle?) -> Void

    private nonisolated(unsafe) static let library = dlopen("/usr/lib/libicucore.dylib", RTLD_LAZY)

    static func function<T>(_ name: String, as type: T.Type = T.self) -> T {
        guard let symbol = dlsym(library, name) else {
            preconditionFailure("libicucore has no \(name)")
        }
        return unsafeBitCast(symbol, to: type)
    }

    /// Runs a call that writes UTF-16 text, and runs it again when the text needs more room.
    /// Returns nil when the call fails.
    static func text(_ body: (Units, Int32, StatusPointer) -> Int32) -> JSString? {
        var capacity = 128
        while true {
            var status: Status = 0
            var needed = 0
            let result = withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity) { buffer in
                needed = Int(body(buffer.baseAddress!, Int32(capacity), &status))
                return status <= 0 ? JSString(units: UnsafeBufferPointer(rebasing: buffer[..<needed])) : nil
            }
            guard status == bufferOverflow else { return result }
            capacity = needed + 1
        }
    }

    /// The same for calls that write ASCII identifiers.
    static func identifier(
        _ body: (UnsafeMutablePointer<CChar>, Int32, StatusPointer) -> Int32
    ) -> String? {
        var status: Status = 0
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 512) { buffer in
            let length = Int(body(buffer.baseAddress!, 512, &status))
            guard status <= 0, length < 512 else { return nil }
            return String(decoding: buffer[..<length].map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
    }

    private static let bufferOverflow: Status = 15

    /// The library's own identifier for a BCP 47 tag.
    static func localeID(_ tag: String) -> String {
        let convert:
            @convention(c) (
                Name, UnsafeMutablePointer<CChar>, Int32, UnsafeMutablePointer<Int32>?, StatusPointer
            ) -> Int32 = function("uloc_forLanguageTag")
        return identifier { convert(tag, $0, $1, nil, $2) } ?? tag
    }

    static func languageTag(_ localeID: String) -> String? {
        let convert: @convention(c) (Name, UnsafeMutablePointer<CChar>, Int32, Int8, StatusPointer) -> Int32 =
            function("uloc_toLanguageTag")
        return identifier { convert(localeID, $0, $1, 1, $2) }
    }

    /// Reads and closes an enumeration of identifiers.
    static func identifiers(_ open: (StatusPointer) -> Handle?) -> [String] {
        typealias Next =
            @convention(c) (Handle?, UnsafeMutablePointer<Int32>?, StatusPointer) -> Name?
        let next: Next = function("uenum_next")
        let close: Close = function("uenum_close")
        var status: Status = 0
        guard let enumeration = open(&status) else { return [] }
        defer { close(enumeration) }
        var result: [String] = []
        while status <= 0, let name = next(enumeration, nil, &status) {
            result.append(String(cString: name))
        }
        return result
    }
}

/// A library object that is closed with its last reference.
class UnicodeObject {
    let handle: UnicodeLibrary.Handle
    private let close: UnicodeLibrary.Close

    init(close: String, _ open: (UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle?) throws {
        var status: UnicodeLibrary.Status = 0
        let opened = open(&status)
        self.close = UnicodeLibrary.function(close)
        guard let opened, status <= 0 else {
            if let opened { self.close(opened) }
            throw JSError.range("the locale data is unavailable")
        }
        handle = opened
    }

    deinit { close(handle) }
}

/// A formatted value whose spans carry field types.
final class UnicodeFormattedText: UnicodeObject {
    enum Category: Int32 {
        case number = 2
        case list = 3
    }

    private let valueFunction: String

    init(open: String, close: String, asValue: String) throws {
        valueFunction = asValue
        let open: @convention(c) (UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle? =
            UnicodeLibrary.function(open)
        try super.init(close: close) { open($0) }
    }

    private var value: UnicodeLibrary.Handle? {
        let convert:
            @convention(c) (UnicodeLibrary.Handle?, UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle? =
                UnicodeLibrary.function(valueFunction)
        var status: UnicodeLibrary.Status = 0
        return convert(handle, &status)
    }

    var units: [UInt16] {
        let read:
            @convention(c) (
                UnicodeLibrary.Handle?, UnsafeMutablePointer<Int32>, UnicodeLibrary.StatusPointer
            ) -> UnicodeLibrary.ConstantUnits? = UnicodeLibrary.function("ufmtval_getString")
        var status: UnicodeLibrary.Status = 0
        var length: Int32 = 0
        guard let text = read(value, &length, &status), status <= 0 else { return [] }
        return Array(UnsafeBufferPointer(start: text, count: Int(length)))
    }

    func fields(_ category: Category) -> [(field: Int32, range: Range<Int>)] {
        typealias Status = UnicodeLibrary.StatusPointer
        typealias Handle = UnicodeLibrary.Handle
        let constrain: @convention(c) (Handle?, Int32, Status) -> Void =
            UnicodeLibrary.function("ucfpos_constrainCategory")
        let next: @convention(c) (Handle?, Handle?, Status) -> Int8 =
            UnicodeLibrary.function("ufmtval_nextPosition")
        let field: @convention(c) (Handle?, Status) -> Int32 = UnicodeLibrary.function("ucfpos_getField")
        let indexes:
            @convention(c) (Handle?, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>, Status)
                -> Void = UnicodeLibrary.function("ucfpos_getIndexes")
        let open: @convention(c) (Status) -> Handle? = UnicodeLibrary.function("ucfpos_open")
        let close: UnicodeLibrary.Close = UnicodeLibrary.function("ucfpos_close")
        var status: UnicodeLibrary.Status = 0
        guard let position = open(&status) else { return [] }
        defer { close(position) }
        constrain(position, category.rawValue, &status)
        var result: [(field: Int32, range: Range<Int>)] = []
        let value = value
        while status <= 0, next(value, position, &status) != 0 {
            var start: Int32 = 0
            var end: Int32 = 0
            indexes(position, &start, &end, &status)
            result.append((field(position, &status), Int(start)..<Int(end)))
        }
        return result
    }
}
