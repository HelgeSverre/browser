import Foundation

/// The text that a pattern is matched against. An index counts code units, which for ASCII are bytes.
struct JSRegExpInput {
    /// The characters of an ASCII text.
    let narrow: UnsafePointer<UInt8>?
    /// The code units of any other text.
    let wide: UnsafePointer<UInt16>?
    let count: Int

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        // An empty buffer can have no address, and still is a text.
        narrow = bytes.baseAddress ?? UnsafePointer(bitPattern: 1)
        wide = nil
        count = bytes.count
    }

    init(_ units: UnsafeBufferPointer<UInt16>) {
        narrow = nil
        wide = units.baseAddress
        count = units.count
    }

    @inline(__always)
    subscript(index: Int) -> UInt32 {
        if let narrow { return UInt32(narrow[index]) }
        return UInt32(wide.unsafelyUnwrapped[index])
    }

    func substring(_ start: Int, _ end: Int) -> JSString {
        if let narrow {
            return JSString(ascii: UnsafeBufferPointer(start: narrow + start, count: end - start))
        }
        return JSString(units: UnsafeBufferPointer(start: wide.unsafelyUnwrapped + start, count: end - start))
    }

    /// The code point at an index before the end.
    @inline(__always)
    func codePoint(at index: Int) -> (value: UInt32, length: Int) {
        let unit = self[index]
        guard unit & 0xFC00 == 0xD800, index + 1 < count else { return (unit, 1) }
        let next = self[index + 1]
        guard next & 0xFC00 == 0xDC00 else { return (unit, 1) }
        return (0x10000 + ((unit & 0x3FF) << 10 | next & 0x3FF), 2)
    }

    /// The code point that ends at an index after the start.
    @inline(__always)
    func codePoint(before index: Int) -> (value: UInt32, length: Int) {
        let unit = self[index - 1]
        guard unit & 0xFC00 == 0xDC00, index > 1 else { return (unit, 1) }
        let previous = self[index - 2]
        guard previous & 0xFC00 == 0xD800 else { return (unit, 1) }
        return (0x10000 + ((previous & 0x3FF) << 10 | unit & 0x3FF), 2)
    }

    /// Whether an index is between the two halves of a surrogate pair.
    func splitsPair(at index: Int) -> Bool {
        self[index] & 0xFC00 == 0xDC00 && self[index - 1] & 0xFC00 == 0xD800
    }

    /// The index behind the character at `index`, which can lie beyond the end.
    @inline(__always)
    func index(after index: Int, isUnicode: Bool) -> Int {
        guard isUnicode, wide != nil, index < count else { return index + 1 }
        return index + codePoint(at: index).length
    }

    fileprivate static func isLineEnd(_ unit: UInt32) -> Bool {
        unit == 10 || unit == 13 || unit == 0x2028 || unit == 0x2029
    }

    fileprivate func isWord(at index: Int, folds: Bool) -> Bool {
        guard index >= 0, index < count else { return false }
        switch self[index] {
        case 48...57, 65...90, 95, 97...122: return true
        case 0x17F, 0x212A: return folds
        default: return false
        }
    }
}

/// The memory of a search, which later ones use again.
///
/// Script can start another search before one ends, which then needs a workspace of its own.
final class JSRegExpWorkspace {
    /// The room that stays allocated between two searches, in elements.
    private static let keptCapacity = 1 << 14

    /// The captures of a match, two for each group, and behind them the other registers. A group that
    /// took no part has -1.
    private(set) var registers = UnsafeMutablePointer<Int>.allocate(capacity: 32)
    private var registerCapacity = 32
    /// The choices and what they have to restore. An entry is a register and its old value, or a place in
    /// the code and a position. Below the place of a run there is one more word.
    fileprivate private(set) var stack = UnsafeMutablePointer<Int>.allocate(capacity: 256)
    fileprivate private(set) var stackCapacity = 256
    var isInUse = false
    /// The captures of several matches.
    var offsets: [Int] = []

    /// The bytes of a short ASCII text.
    private var ascii = UnsafeMutablePointer<UInt8>.allocate(capacity: 16)
    private var asciiCapacity = 16
    /// The last text that was not ASCII, whose bytes stay at their address while it is here.
    private var text = ""
    private var address: UnsafeRawPointer?
    private var units = UnsafeMutableBufferPointer<UInt16>(start: nil, count: 0)
    private var unitCount = 0

    deinit {
        registers.deallocate()
        stack.deallocate()
        ascii.deallocate()
        units.deallocate()
    }

    /// Gives back what a large search needed.
    func trim() {
        if stackCapacity > Self.keptCapacity {
            stack.deallocate()
            stack = .allocate(capacity: 256)
            stackCapacity = 256
        }
        if offsets.capacity > Self.keptCapacity { offsets = [] }
    }

    fileprivate func reset(_ program: JSRegExpProgram) {
        if program.registerCount > registerCapacity {
            registers.deallocate()
            registerCapacity = program.registerCount
            registers = .allocate(capacity: registerCapacity)
        }
        for index in 0..<program.registerCount { registers[index] = -1 }
    }

    @inline(never)
    fileprivate func growStack(_ used: Int) {
        let larger = UnsafeMutablePointer<Int>.allocate(capacity: stackCapacity * 2)
        larger.moveInitialize(from: stack, count: used)
        stack.deallocate()
        stack = larger
        stackCapacity *= 2
    }

    /// The code units of a text, which stay valid while the text lives and the workspace has no other one.
    @inline(__always)
    func input(for text: JSString) -> JSRegExpInput {
        if let bytes = text.stableASCII { return JSRegExpInput(bytes) }
        return copiedInput(for: text)
    }

    private func copiedInput(for text: JSString) -> JSRegExpInput {
        if text.isASCII {
            return text.withUTF8 { source in
                if asciiCapacity < source.count {
                    ascii.deallocate()
                    asciiCapacity = source.count
                    ascii = .allocate(capacity: asciiCapacity)
                }
                for index in 0..<source.count { ascii[index] = source[index] }
                return JSRegExpInput(UnsafeBufferPointer(start: ascii, count: source.count))
            }
        }
        if let units = text.unpairedUnits { return units.withUnsafeBufferPointer { JSRegExpInput($0) } }
        return JSRegExpInput(transcoded(text.text))
    }

    private func transcoded(_ string: String) -> UnsafeBufferPointer<UInt16> {
        var string = string
        string.withUTF8 { bytes in
            // A short string is stored inside of the value, and has no address of its own.
            let isShared = bytes.count > 15
            let start = UnsafeRawPointer(bytes.baseAddress)
            if isShared, start == address, bytes.count == text.utf8.count { return }
            if units.count < bytes.count {
                units.deallocate()
                units = .allocate(capacity: max(bytes.count, 64))
            }
            unitCount = JSString.transcode(bytes, to: units.baseAddress.unsafelyUnwrapped)
            address = isShared ? start : nil
        }
        if address != nil { text = string }
        return UnsafeBufferPointer(rebasing: units[..<unitCount])
    }
}

extension JSRegExpProgram {
    /// How much work goes between two calls of the clock of a search. A start that is ruled out is one step
    /// of a script, and so are 16 instructions or characters of a run.
    private static let workPerCall = 1024

    /// Finds the first match that starts at `start` or later, or only at `start` for a sticky search. The
    /// workspace has its captures. `tick` is told how many steps the search has taken, now and then
    /// and at the end.
    ///
    /// The bytecode of the pattern runs here. A choice goes on the stack, together with the old values of
    /// the registers that change after it. An instruction that does not match falls out of the `switch`,
    /// to the last choice.
    func search(
        _ input: JSRegExpInput,
        from start: Int,
        sticky: Bool,
        _ workspace: JSRegExpWorkspace,
        tick: (Int) throws -> Void
    ) throws -> Bool {
        guard start <= input.count else { return false }
        workspace.reset(self)
        // An index inside of a character stands for that character.
        let start =
            self.isUnicode && start > 0 && start < input.count && input.splitsPair(at: start)
            ? start - 1 : start
        let code = code
        let sets = sets
        let isUnicode = isUnicode && input.wide != nil
        let count = input.count
        let registers = workspace.registers
        var stack = workspace.stack
        var limit = workspace.stackCapacity - 3
        var height = 0
        var work = Self.workPerCall

        var origin = firstStart(in: input, from: start, sticky: sticky)
        guard origin >= 0 else {
            try tick(1 + (isAnchored ? 0 : count - start))
            return false
        }
        work -= (origin - start) << 4
        var position = origin
        var pc = 0

        // Entries of the stack. The check for room is made for three words at once.
        @inline(__always)
        func push(_ first: Int, _ second: Int) {
            stack[height] = first
            stack[height + 1] = second
            height += 2
        }
        @inline(__always)
        func save(_ register: Int, _ value: Int) {
            push(~register, registers[register])
            registers[register] = value
        }

        while true {
            if height > limit {
                workspace.growStack(height)
                stack = workspace.stack
                limit = workspace.stackCapacity - 3
            }
            if work < 0 {
                let done = Self.workPerCall - work
                try tick(done >> 4)
                work += done & ~15
            }
            let operands = code + pc + 1
            // The compiler of patterns writes no other values.
            switch unsafeBitCast(UInt8(truncatingIfNeeded: code[pc]), to: JSRegExpOpcode.self) {
            case .accept:
                try tick(1 + (Self.workPerCall - work) >> 4)
                return true
            case .unit:
                if position < count, input[position] == UInt32(bitPattern: operands[0]) {
                    position += 1
                    pc += 2
                    continue
                }
            case .unitBack:
                if position > 0, input[position - 1] == UInt32(bitPattern: operands[0]) {
                    position -= 1
                    pc += 2
                    continue
                }
            case .either:
                if position < count {
                    let unit = Int32(bitPattern: input[position])
                    if unit == operands[0] || unit == operands[1] {
                        position += 1
                        pc += 3
                        continue
                    }
                }
            case .text:
                let length = Int(operands[0])
                if length <= count - position {
                    var index = 0
                    while index < length,
                        input[position + index] == UInt32(bitPattern: operands[index + 1])
                    {
                        index += 1
                    }
                    work -= index
                    if index == length {
                        position += length
                        pc += 2 + length
                        continue
                    }
                }
            case .set:
                if position < count {
                    let unit = input[position]
                    let set = sets + Int(operands[0])
                    if unit < 128 {
                        if set.pointee.containsASCII(unit) {
                            position += 1
                            pc += 2
                            continue
                        }
                    } else {
                        let (value, length) = isUnicode ? input.codePoint(at: position) : (unit, 1)
                        if set.pointee.containsOther(value) {
                            position += length
                            pc += 2
                            continue
                        }
                    }
                }
            case .setBack:
                if position > 0 {
                    let (value, length) =
                        isUnicode ? input.codePoint(before: position) : (input[position - 1], 1)
                    if sets[Int(operands[0])].contains(value) {
                        position -= length
                        pc += 2
                        continue
                    }
                }
            case .strings, .stringsBack:
                let isBackward = code[pc] == Int32(JSRegExpOpcode.stringsBack.rawValue)
                pc += 3
                var node = trie + Int(operands[0])
                var cursor = position
                var matched = -1
                while isBackward ? cursor > 0 : cursor < count {
                    var (value, length) =
                        isBackward ? input.codePoint(before: cursor) : input.codePoint(at: cursor)
                    if operands[1] != 0 { value = Self.canonicalize(value, unicode: true) }
                    guard let next = child(value, of: node) else { break }
                    work -= 1
                    node = trie + next
                    cursor += isBackward ? -length : length
                    if node[0] != 0 {
                        // The longest match comes first and the shorter ones stay as choices.
                        if matched >= 0 {
                            if height > limit {
                                workspace.growStack(height)
                                stack = workspace.stack
                                limit = workspace.stackCapacity - 3
                            }
                            push(pc, matched)
                        }
                        matched = cursor
                    }
                }
                if matched >= 0 {
                    position = matched
                    continue
                }
            case .lineStart:
                if position == 0 {
                    pc += 1
                    continue
                }
            case .lineStartMultiline:
                if position == 0 || JSRegExpInput.isLineEnd(input[position - 1]) {
                    pc += 1
                    continue
                }
            case .lineEnd:
                if position == count {
                    pc += 1
                    continue
                }
            case .lineEndMultiline:
                if position == count || JSRegExpInput.isLineEnd(input[position]) {
                    pc += 1
                    continue
                }
            case .wordBoundary:
                let folds = operands[1] != 0
                let isBoundary =
                    input.isWord(at: position - 1, folds: folds) != input.isWord(at: position, folds: folds)
                if isBoundary != (operands[0] != 0) {
                    pc += 3
                    continue
                }
            case .split:
                work -= 1
                push(Int(operands[1]), position)
                pc = Int(operands[0])
                continue
            case .choose:
                work -= 1
                let first = sets + Int(operands[2])
                let second = sets + Int(operands[3])
                let takesFirst: Bool
                let takesSecond: Bool
                if position < count {
                    let unit = input[position]
                    takesFirst = first.pointee.contains(unit)
                    takesSecond = second.pointee.contains(unit)
                } else {
                    takesFirst = first.pointee.atEnd
                    takesSecond = second.pointee.atEnd
                }
                if takesFirst {
                    if takesSecond { push(Int(operands[1]), position) }
                    pc = Int(operands[0])
                    continue
                }
                if takesSecond {
                    pc = Int(operands[1])
                    continue
                }
            case .jump:
                pc = Int(operands[0])
                continue
            case .repeat:
                work -= 1
                pc = Int(operands[0])
                continue
            case .save:
                let register = Int(operands[0])
                pc += 2
                // The whole match starts before every choice and ends after all of them.
                if register < 2 { registers[register] = position } else { save(register, position) }
                continue
            case .clear:
                pc += 3
                for register in Int(operands[0])..<Int(operands[1]) where registers[register] != -1 {
                    if height > limit {
                        workspace.growStack(height)
                        stack = workspace.stack
                        limit = workspace.stackCapacity - 3
                    }
                    work -= 1
                    save(register, -1)
                }
                continue
            case .counterStart:
                pc += 2
                save(Int(operands[0]), 0)
                continue
            case .loop:
                let repetitions = registers[Int(operands[0])]
                let maximum = Int(operands[2])
                let exit = Int(operands[4])
                if repetitions < Int(operands[1]) {
                    pc += 6
                } else if maximum >= 0, repetitions >= maximum {
                    pc = exit
                } else if operands[3] != 0 {
                    push(exit, position)
                    pc += 6
                } else {
                    push(pc + 6, position)
                    pc = exit
                }
                continue
            case .next:
                work -= 1
                let counter = Int(operands[0])
                let mark = Int(operands[2])
                if mark < 0 || registers[counter] < Int(operands[1]) || registers[mark] != position {
                    save(counter, registers[counter] + 1)
                    pc = Int(operands[3])
                    continue
                }
            case .mark:
                pc += 2
                save(Int(operands[0]), position)
                continue
            case .progress:
                if registers[Int(operands[0])] != position {
                    pc += 2
                    continue
                }
            case .runPossessive, .runGreedy:
                let first = position
                let minimum = Int(operands[1])
                let maximum = Int(operands[2])
                var least = position
                if !isUnicode {
                    position = runEnd(
                        sets[Int(operands[0])],
                        in: input,
                        from: position,
                        to: maximum >= 0 && maximum < count - position ? position + maximum : count
                    )
                    least += minimum
                } else {
                    var repetitions = 0
                    while position < count, maximum < 0 || repetitions < maximum {
                        let (value, length) = input.codePoint(at: position)
                        guard sets[Int(operands[0])].contains(value) else { break }
                        position += length
                        repetitions += 1
                        if repetitions <= minimum { least = position }
                    }
                    if repetitions < minimum { least = .max }
                }
                work -= position - first
                if position >= least {
                    if position > least, code[pc] == Int32(JSRegExpOpcode.runGreedy.rawValue) {
                        stack[height] = least
                        height += 1
                        push(pc + 4, position)
                    }
                    pc += 6
                    continue
                }
            case .runBack:
                // One repetition less, and more of them while the next character is not possible.
                height -= 1
                let least = stack[height]
                let first = position
                let following = operands[0] >= 0 ? sets + Int(operands[0]) : nil
                var isPossible = false
                repeat {
                    if isUnicode, position - 2 >= least, input[position - 1] & 0xFC00 == 0xDC00,
                        input[position - 2] & 0xFC00 == 0xD800
                    {
                        position -= 2
                    } else {
                        position -= 1
                    }
                    isPossible = following?.pointee.contains(input[position]) ?? true
                } while !isPossible && position > least
                work -= first - position
                if isPossible {
                    if position > least {
                        height += 1
                        push(pc, position)
                    }
                    pc += 2
                    continue
                }
            case .runLazy:
                // `runMore` decides whether what follows can match here.
                let set = sets + Int(operands[0])
                let minimum = Int(operands[1])
                let maximum = Int(operands[2])
                var repetitions = 0
                while repetitions < minimum, position < count {
                    let (value, length) = isUnicode ? input.codePoint(at: position) : (input[position], 1)
                    guard set.pointee.contains(value) else { break }
                    position += length
                    repetitions += 1
                }
                work -= repetitions
                if repetitions == minimum {
                    stack[height] = maximum < 0 ? .max : maximum - minimum
                    height += 1
                    push(pc + 4, position)
                    pc += 6
                    continue
                }
            case .runMore:
                height -= 1
                var remaining = stack[height]
                let set = sets + Int(operands[-4])
                let following = operands[0] >= 0 ? sets + Int(operands[0]) : nil
                let first = position
                var isPossible = false
                while !isPossible, remaining > 0, position < count {
                    let (value, length) = isUnicode ? input.codePoint(at: position) : (input[position], 1)
                    guard set.pointee.contains(value) else { break }
                    position += length
                    remaining -= 1
                    if let following {
                        isPossible =
                            position < count
                            ? following.pointee.contains(input[position]) : following.pointee.atEnd
                    } else {
                        isPossible = true
                    }
                }
                work -= position - first
                if isPossible {
                    stack[height] = remaining
                    height += 1
                    push(pc, position)
                    pc += 2
                    continue
                }
            case .backreference:
                let groups = Int(operands[0])
                var length = 0
                var from = 0
                for index in 0..<groups {
                    let group = Int(operands[3 + index]) * 2
                    if registers[group] >= 0, registers[group + 1] >= 0 {
                        from = registers[group]
                        length = registers[group + 1] - from
                        break
                    }
                }
                let end = match(
                    from,
                    length,
                    in: input,
                    at: position,
                    folds: operands[1] != 0,
                    isBackward: operands[2] != 0
                )
                work -= length
                if end >= 0 {
                    position = end
                    pc += 4 + groups
                    continue
                }
            case .look:
                let register = Int(operands[1])
                registers[register] = height
                registers[register + 1] = position
                // Without a match of its body, a negated one goes on behind it.
                if operands[0] != 0 { push(Int(operands[2]), position) }
                pc += 4
                continue
            case .lookEnd:
                let register = Int(operands[1])
                let base = registers[register]
                if operands[0] == 0 {
                    position = registers[register + 1]
                    height = dropChoices(stack, from: base, to: height)
                    pc += 3
                    continue
                }
                // Undo everything that the body did, together with its choices.
                while height > base {
                    height -= 2
                    let entry = stack[height]
                    if entry < 0 {
                        registers[~entry] = stack[height + 1]
                    } else if hasExtraWord(entry) {
                        height -= 1
                    }
                }
            }

            work -= 1
            while true {
                if height == 0 {
                    // No choice is left for this start.
                    let next = sticky ? -1 : nextStart(in: input, after: origin)
                    guard next >= 0 else {
                        let ruledOut = sticky || isAnchored ? 0 : count - origin
                        try tick(1 + ruledOut + (Self.workPerCall - work) >> 4)
                        return false
                    }
                    work -= (next - origin) << 4
                    origin = next
                    position = next
                    pc = 0
                    break
                }
                height -= 2
                let entry = stack[height]
                if entry >= 0 {
                    pc = entry
                    position = stack[height + 1]
                    break
                }
                registers[~entry] = stack[height + 1]
            }
        }
    }

    // MARK: Starts

    /// The first index from `index` on where a match can start, or -1.
    private func firstStart(in input: JSRegExpInput, from index: Int, sticky: Bool) -> Int {
        if isAnchored, index > 0 { return -1 }
        guard let startSet else { return index }
        if sticky || isAnchored {
            let isPossible = index < input.count ? startSet.contains(input[index]) : startSet.atEnd
            return isPossible ? index : -1
        }
        if let narrow = input.narrow {
            if let startByte {
                guard index < input.count,
                    let found = memchr(narrow + index, Int32(startByte), input.count - index)
                else { return -1 }
                return UnsafeRawPointer(found) - UnsafeRawPointer(narrow)
            }
            var index = index
            while index < input.count {
                if startSet.containsASCII(UInt32(narrow[index])) { return index }
                index += 1
            }
        } else {
            var index = index
            while index < input.count {
                if startSet.contains(input[index]) { return index }
                index += 1
            }
        }
        return startSet.atEnd ? input.count : -1
    }

    /// The next index where a match can start after none did at `index`, or -1.
    private func nextStart(in input: JSRegExpInput, after index: Int) -> Int {
        guard index < input.count, !isAnchored else { return -1 }
        var next = input.index(after: index, isUnicode: isUnicode)
        if let startRun, startRun.contains(isUnicode ? input.codePoint(at: index).value : input[index]) {
            while next < input.count {
                let (value, length) = isUnicode ? input.codePoint(at: next) : (input[next], 1)
                guard startRun.contains(value) else { break }
                next += length
            }
        }
        return firstStart(in: input, from: next, sticky: false)
    }

    // MARK: Parts of instructions

    /// The index of the first code unit from `start` on that is not in the set, at most `end`.
    @inline(__always)
    private func runEnd(_ set: JSRegExpSet, in input: JSRegExpInput, from start: Int, to end: Int) -> Int {
        var index = start
        if let narrow = input.narrow {
            while index < end, set.containsASCII(UInt32(narrow[index])) { index += 1 }
        } else {
            let wide = input.wide.unsafelyUnwrapped
            while index < end, set.contains(UInt32(wide[index])) { index += 1 }
        }
        return index
    }

    private func child(_ value: UInt32, of node: UnsafePointer<Int32>) -> Int? {
        var low = 0
        var high = Int(node[1]) - 1
        while low <= high {
            let middle = (low + high) >> 1
            let key = UInt32(bitPattern: node[2 + middle * 2])
            if key == value { return Int(node[3 + middle * 2]) }
            if key < value { low = middle + 1 } else { high = middle - 1 }
        }
        return nil
    }

    /// Where the text of a capture ends when it is read again at `position`, or -1 if it is not there.
    private func match(
        _ start: Int,
        _ length: Int,
        in input: JSRegExpInput,
        at position: Int,
        folds: Bool,
        isBackward: Bool
    ) -> Int {
        guard length > 0 else { return position }
        if folds, isUnicode {
            var captured = isBackward ? start + length : start
            var position = position
            while isBackward ? captured > start : captured < start + length {
                guard isBackward ? position > 0 : position < input.count else { return -1 }
                let left = isBackward ? input.codePoint(before: captured) : input.codePoint(at: captured)
                let right = isBackward ? input.codePoint(before: position) : input.codePoint(at: position)
                guard
                    left.value == right.value
                        || Self.canonicalize(left.value, unicode: true)
                            == Self.canonicalize(right.value, unicode: true)
                else { return -1 }
                captured += isBackward ? -left.length : left.length
                position += isBackward ? -right.length : right.length
            }
            return position
        }
        let first = isBackward ? position - length : position
        guard first >= 0, length <= input.count - first else { return -1 }
        for offset in 0..<length {
            let left = input[start + offset]
            let right = input[first + offset]
            guard
                left == right
                    || folds
                        && Self.canonicalize(left, unicode: false)
                            == Self.canonicalize(right, unicode: false)
            else { return -1 }
        }
        return isBackward ? first : first + length
    }

    /// Whether the choice of an instruction has a word below its entry.
    @inline(__always)
    private func hasExtraWord(_ pc: Int) -> Bool {
        let opcode = code[pc]
        return opcode == Int32(JSRegExpOpcode.runBack.rawValue)
            || opcode == Int32(JSRegExpOpcode.runMore.rawValue)
    }

    /// Removes the choices of a part of the stack. What restores registers stays, for the choices below.
    private func dropChoices(_ stack: UnsafeMutablePointer<Int>, from base: Int, to height: Int) -> Int {
        var read = height
        var write = height
        while read > base {
            read -= 2
            let entry = stack[read]
            if entry >= 0 {
                if hasExtraWord(entry) { read -= 1 }
                continue
            }
            write -= 2
            stack[write + 1] = stack[read + 1]
            stack[write] = entry
        }
        (stack + base).update(from: stack + write, count: height - write)
        return base + height - write
    }
}
