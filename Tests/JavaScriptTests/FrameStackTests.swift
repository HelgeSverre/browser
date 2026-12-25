import Testing

@testable import JavaScript

@Suite("Registers and frames of running functions")
struct FrameStackTests {
    private static let step = 1 << 20

    @Test("registers start as undefined and stay where they are while others come and go")
    func registers() throws {
        var stack = JSFrameStack()
        defer { stack.deallocate() }
        let first = try stack.reserve(2)
        first[1] = .number(1)
        // More than one step of memory.
        let count = 3 * Self.step / MemoryLayout<JSValue>.stride
        for _ in 0..<2 {
            let second = try stack.reserve(count)
            #expect(second == first + 2)
            for index in [0, count - 1] {
                guard case .undefined = second[index] else {
                    Issue.record("register \(index) has a value")
                    return
                }
                second[index] = .string("a value that has to be released")
            }
            stack.release(second, count: count)
        }
        guard case .number(1) = first[1] else {
            Issue.record("the register lost its value")
            return
        }
        stack.release(first, count: 2)
    }

    @Test("a call that does not fit is a RangeError, and the room can be used again")
    func exhaustion() throws {
        var stack = JSFrameStack(registerBytes: 1 << 20, frameBytes: 1 << 18)
        defer { stack.deallocate() }
        let count = (1 << 20) / MemoryLayout<JSValue>.stride
        let all = try stack.reserve(count)
        #expect(throws: JSError.range("call nesting is too deep")) { try stack.reserve(1) }
        stack.release(all, count: count)
        #expect(try stack.reserve(1) == all)
        stack.release(all, count: 1)

        var frames: [JSFramePointer] = []
        #expect(throws: JSError.range("call nesting is too deep")) {
            while true { frames.append(try stack.push()) }
        }
        #expect(frames.count == (1 << 18) / MemoryLayout<JSFrame>.stride)
        for frame in frames.reversed() { stack.pop(frame) }
        #expect(try stack.push() == frames[0])
    }

    @Test("memory that only deep calls need is given back, but none that is in use")
    func trimming() throws {
        var stack = JSFrameStack()
        defer { stack.deallocate() }
        let count = 2 * Self.step / MemoryLayout<JSValue>.stride
        let low = try stack.reserve(count)
        let high = try stack.reserve(2 * count)
        low[count - 1] = .number(1)
        stack.release(high, count: 2 * count)
        let deep = stack.extent
        stack.trim()
        let used = stack.extent
        #expect(used < deep)
        guard case .number(1) = low[count - 1] else {
            Issue.record("a register in use lost its value")
            return
        }
        // The memory that was given back can be used again.
        let again = try stack.reserve(2 * count)
        #expect(again == high)
        again[2 * count - 1] = .number(2)
        stack.release(again, count: 2 * count)
        stack.release(low, count: count)
        stack.trim()
        #expect(stack.extent < used)
    }

    @Test("runaway recursion ends in a RangeError for any number of local names", arguments: [10, 1000])
    func recursion(localCount: Int) throws {
        let context = JSContext()
        let names = (0..<localCount).map { "v\($0) = n" }.joined(separator: ", ")
        let result = try context.evaluate(
            """
            (function () {
              function forever(n) { var \(names); return forever(n) + v0; }
              function viaMap(n) { var \(names); return [n].map(viaMap).length + v0; }
              function down(n) { var \(names); return n === 0 ? 0 : 1 + down(n - 1); }
              const name = f => { try { f(1); } catch (e) { return e.name; } };
              return [name(forever), down(20), name(viaMap), down(20)].join();
            })()
            """
        )
        #expect(result.description == "RangeError,20,RangeError,20")
    }

    @Test("a function can have more local names than a step of memory holds")
    func manyNames() throws {
        let count = 50_000
        let names = (0..<count).map { "v\($0) = \($0)" }.joined(separator: ", ")
        let result = try JSContext().evaluate(
            "(function () { var \(names); return v0 + v\(count - 1); })()"
        )
        #expect(result.description == "49999")
    }
}
