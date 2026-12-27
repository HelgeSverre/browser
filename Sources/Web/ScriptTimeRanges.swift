import Foundation
import JavaScript

/// HTML TimeRanges. Each object is a snapshot of the ranges at the time of the read.
final class ScriptTimeRanges {
    private let ranges: [ClosedRange<Double>]

    private init(_ ranges: [ClosedRange<Double>]) {
        self.ranges = ranges
    }

    static func install(in context: JSContext, staged: Bool = false) -> JSObject {
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("length") { .number(Double(try require($0).ranges.count)) }
            for (name, endpoint) in [
                ("start", \ClosedRange<Double>.lowerBound), ("end", \ClosedRange<Double>.upperBound),
            ] {
                interface.method(name, length: 1) { [weak context] receiver, arguments in
                    let ranges = try require(receiver).ranges
                    guard let context, let argument = arguments.first else {
                        throw JSError.type("TimeRanges.\(name) requires an index")
                    }
                    let index = Int(UInt32(bitPattern: try context.int32(argument)))
                    guard ranges.indices.contains(index) else {
                        throw JSHostException(
                            "IndexSizeError",
                            "Time range index is outside the available ranges"
                        )
                    }
                    return .number(ranges[index][keyPath: endpoint])
                }
            }
        }
        return staged
            ? context.makeLazyHostInterface("TimeRanges", configure: configure)
            : context.installHostInterface("TimeRanges", configure: configure)
    }

    private static func require(_ receiver: JSValue) throws -> ScriptTimeRanges {
        guard case .object(let object) = receiver, let ranges = object.hostState as? ScriptTimeRanges else {
            throw JSError.type("Expected a TimeRanges object")
        }
        return ranges
    }

    fileprivate static func make(
        _ ranges: [ClosedRange<Double>],
        prototype: JSObject,
        in context: JSContext
    ) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = ScriptTimeRanges(ranges)
        return .object(object)
    }
}

extension ScriptBridge {
    func makeTimeRanges(_ ranges: [ClosedRange<Double>]) -> JSValue {
        ScriptTimeRanges.make(ranges, prototype: timeRangesPrototype, in: context)
    }
}
