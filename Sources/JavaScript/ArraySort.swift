/// A stable sort that uses the parts which are in order already, for a comparison that can run a script and
/// throw. It moves the numbers of the items and never the items.
struct JSOrderSort {
    /// A part of the order that is sorted.
    private struct Run {
        var start: Int
        var end: Int
    }

    /// Memory for as many numbers as there are items, which `sort` fills.
    let order: UnsafeMutablePointer<UInt32>
    /// The same for the work of `sort`.
    let spare: UnsafeMutablePointer<UInt32>
    let count: Int

    /// Writes the numbers below `count` in the order of the items that they stand for. `precedes` says
    /// whether the first item belongs before the second one.
    ///
    /// This is a powersort: the runs merge in an order that is close to the one with the fewest comparisons.
    @inline(__always)
    func sort(_ precedes: (Int, Int) throws -> Bool) rethrows {
        for index in 0..<count { (order + index).initialize(to: UInt32(truncatingIfNeeded: index)) }
        guard count > 1 else { return }
        var waiting: [(run: Run, power: Int)] = []
        var run = try nextRun(from: 0, precedes)
        while run.end < count {
            let next = try nextRun(from: run.end, precedes)
            let power = power(run, next)
            while let last = waiting.last, last.power > power {
                waiting.removeLast()
                run = try merge(last.run, run, precedes)
            }
            waiting.append((run, power))
            run = next
        }
        while let last = waiting.popLast() { run = try merge(last.run, run, precedes) }
    }

    /// How often halving the whole order puts the middles of two neighbors in different parts.
    private func power(_ first: Run, _ second: Run) -> Int {
        var (low, high) = (first.start + first.end, second.start + second.end)
        var power = 0
        while true {
            power += 1
            if low >= count {
                low -= count
                high -= count
            } else if high >= count {
                return power
            }
            low *= 2
            high *= 2
        }
    }

    /// Short runs are extended to this length by inserting items.
    private static let shortestRun = 6

    @inline(never)
    private func nextRun(from start: Int, _ precedes: (Int, Int) throws -> Bool) rethrows -> Run {
        var end = start + 1
        guard end < count else { return Run(start: start, end: count) }
        let isFalling = try precedes(Int(order[end]), Int(order[start]))
        end += 1
        while end < count, try precedes(Int(order[end]), Int(order[end - 1])) == isFalling { end += 1 }
        if isFalling {
            for offset in 0..<(end - start) / 2 {
                let item = order[start + offset]
                order[start + offset] = order[end - 1 - offset]
                order[end - 1 - offset] = item
            }
        }
        while end < min(start + Self.shortestRun, count) {
            let item = order[end]
            var (low, high) = (start, end)
            while low < high {
                let middle = (low + high) / 2
                if try precedes(Int(item), Int(order[middle])) { high = middle } else { low = middle + 1 }
            }
            var place = end
            while place > low {
                order[place] = order[place - 1]
                place -= 1
            }
            order[low] = item
            end += 1
        }
        return Run(start: start, end: end)
    }

    @inline(never)
    private func merge(_ first: Run, _ second: Run, _ precedes: (Int, Int) throws -> Bool) rethrows -> Run {
        let leftCount = first.end - first.start
        spare.update(from: order + first.start, count: leftCount)
        var (left, right, place) = (0, second.start, first.start)
        while left < leftCount, right < second.end {
            if try precedes(Int(order[right]), Int(spare[left])) {
                order[place] = order[right]
                right += 1
            } else {
                order[place] = spare[left]
                left += 1
            }
            place += 1
        }
        // What is left of the second run is in place.
        (order + place).update(from: spare + left, count: leftCount - left)
        return Run(start: first.start, end: second.end)
    }
}

/// Sorts numbers by their bits.
enum JSNumberSort {
    /// An integer for a number that is in the same order. -0 comes before 0 and NaN last.
    @inline(__always)
    static func key(_ number: Double) -> UInt64 {
        if number.isNaN { return .max }
        let bits = number.bitPattern
        return bits >> 63 == 0 ? bits | 1 << 63 : ~bits
    }

    /// The number of a key.
    @inline(__always)
    static func number(_ key: UInt64) -> Double {
        if key == .max { return .nan }
        return Double(bitPattern: key >> 63 == 0 ? ~key : key & ~(1 << 63))
    }

    /// Up to this many keys are inserted one by one.
    private static let fewKeys = 40

    static func sorted(_ keys: consuming [UInt64]) -> [UInt64] {
        let count = keys.count
        guard count > fewKeys else {
            keys.withUnsafeMutableBufferPointer { insert($0) }
            return keys
        }
        var spare = [UInt64](unsafeUninitializedCapacity: count) { $1 = count }
        let isInSpare = keys.withUnsafeMutableBufferPointer { keys in
            spare.withUnsafeMutableBufferPointer { distribute(keys, $0) }
        }
        return isInSpare ? spare : keys
    }

    private static func insert(_ keys: UnsafeMutableBufferPointer<UInt64>) {
        guard keys.count > 1, let base = keys.baseAddress else { return }
        for index in 1..<keys.count {
            let key = base[index]
            var place = index
            while place > 0, base[place - 1] > key {
                base[place] = base[place - 1]
                place -= 1
            }
            base[place] = key
        }
    }

    /// Distributes the keys by one byte after the other, from the lowest one. A byte that all keys have in
    /// common takes no pass. Returns whether the result is in `spare`.
    private static func distribute(
        _ keys: UnsafeMutableBufferPointer<UInt64>,
        _ spare: UnsafeMutableBufferPointer<UInt64>
    ) -> Bool {
        guard var from = keys.baseAddress, var to = spare.baseAddress else { return false }
        let count = keys.count
        var isInSpare = false
        withUnsafeTemporaryAllocation(of: Int.self, capacity: 8 * 256) { counts in
            let counts = counts.baseAddress.unsafelyUnwrapped
            counts.initialize(repeating: 0, count: 8 * 256)
            for index in 0..<count {
                let key = from[index]
                for byte in 0..<8 { counts[byte &* 256 &+ Int(key >> UInt64(byte &* 8) & 255)] &+= 1 }
            }
            for byte in 0..<8 {
                let (places, shift) = (counts + byte * 256, UInt64(byte * 8))
                if places[Int(from[0] >> shift & 255)] == count { continue }
                var next = 0
                for value in 0..<256 {
                    let amount = places[value]
                    places[value] = next
                    next &+= amount
                }
                for index in 0..<count {
                    let key = from[index]
                    let value = Int(key >> shift & 255)
                    to[places[value]] = key
                    places[value] &+= 1
                }
                swap(&from, &to)
                isInSpare.toggle()
            }
        }
        return isInSpare
    }
}

extension JSInterpreter {
    /// `SortIndexedProperties`: sorts by the comparator, or by the text of the values if it is undefined.
    /// `undefined` comes last.
    func sort(_ values: inout [JSValue], comparator: JSValue) throws {
        try values.withUnsafeMutableBufferPointer { try sort($0, comparator: comparator) }
    }

    /// The same for values that no script can reach.
    func sort(_ values: UnsafeMutableBufferPointer<JSValue>, comparator: JSValue) throws {
        guard let first = values.baseAddress, values.count > 1 else { return }
        var count = 0
        for index in values.indices {
            if case .undefined = values[index] { continue }
            if index != count { values.swapAt(index, count) }
            count += 1
        }
        // Room for the numbers of the values, for merging them and for moving the values.
        try withUnsafeTemporaryAllocation(of: JSValue.self, capacity: count) { scratch in
            try withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 2 * count) { orderScratch in
                let moved = scratch.baseAddress.unsafelyUnwrapped
                let numbers = orderScratch.baseAddress.unsafelyUnwrapped
                if case .undefined = comparator {
                    let order = JSOrderSort(order: numbers, spare: numbers + count, count: count)
                    try sortByText(first, order)
                } else {
                    try withCallback(comparator, this: .undefined, maxArguments: 2) { invoke in
                        @inline(__always)
                        func precedes(_ left: Int, _ right: Int) throws -> Bool {
                            try step()
                            let result = try invoke(2) { args, used in
                                if used > 0 { args.store(first[left]) }
                                if used > 1 { (args + 1).store(first[right]) }
                            }
                            if case .number(let number) = result { return number < 0 }
                            return try toNumber(result) < 0
                        }
                        if count <= 8 {
                            for index in 0..<count {
                                (numbers + index).initialize(to: UInt32(truncatingIfNeeded: index))
                            }
                            for index in 1..<count {
                                let item = numbers[index]
                                var place = index
                                while place > 0, try precedes(Int(item), Int(numbers[place - 1])) {
                                    numbers[place] = numbers[place - 1]
                                    place -= 1
                                }
                                numbers[place] = item
                            }
                        } else {
                            let order = JSOrderSort(order: numbers, spare: numbers + count, count: count)
                            try order.sort(precedes)
                        }
                    }
                }
                for index in 0..<count {
                    (moved + index).moveInitialize(from: first + Int(numbers[index]), count: 1)
                }
                first.moveInitialize(from: moved, count: count)
            }
        }
    }

    private func sortByText(_ values: UnsafeMutablePointer<JSValue>, _ order: JSOrderSort) throws {
        var texts: [JSString] = []
        texts.reserveCapacity(order.count)
        for index in 0..<order.count {
            if case .string(let text) = values[index] {
                texts.append(text)
            } else {
                texts.append(try toJSString(values[index]))
            }
        }
        let isNarrow = texts.allSatisfy(\.isNarrow)
        let prefixes = texts.map { $0.orderPrefix(narrow: isNarrow) }
        try order.sort { first, second in
            try step()
            let (left, right) = (prefixes[first], prefixes[second])
            return left == right ? texts[first].precedes(texts[second]) : left < right
        }
    }
}
