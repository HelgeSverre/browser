extension JSBytecode {
    /// One line for each instruction, with the word it starts at.
    var disassembly: String {
        var lines: [String] = []
        var word = 0
        while let instruction = instruction(at: word) {
            let operands = instruction.operands.map { text(of: $0.kind, $0.word, at: instruction.start) }
            let opcode = "\(word): \(instruction.opcode)"
            lines.append(operands.isEmpty ? opcode : opcode + " " + operands.joined(separator: ", "))
            word = instruction.end
        }
        if word < wordCount { lines.append("\(word): invalid \(words[word])") }
        for index in 0..<handlers.count {
            let handler = handlers.start[index]
            let register = text(of: .destination, handler.register, at: 0)
            let range = "\(handler.start)..<\(handler.end)"
            switch handler.kind {
            case .close: lines.append("\(range): close \(register)")
            case .catch, .finally:
                lines.append("\(range): \(handler.kind) \(register) -> \(handler.target)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Where the instruction can go on besides the next instruction, or nil if a table of it is not
    /// inside of `jumpTables`.
    func targets(of instruction: JSInstruction) -> [Int]? {
        var targets: [Int] = []
        for operand in instruction.operands {
            switch operand.kind {
            case .jump, .backJump: targets.append(instruction.start + Int(operand.word))
            case .table:
                let first = Int(operand.word)
                // The words in front of the distances, and those of one entry.
                let (header, entry) = instruction.opcode == .switchInteger ? (2, 1) : (1, 3)
                guard first >= 0, first + header < jumpTables.count else { return nil }
                let count = Int(jumpTables.start[first + header - 1])
                guard count >= 0, count <= (jumpTables.count - first - header - 1) / entry else { return nil }
                targets.append(instruction.start + Int(jumpTables.start[first + header]))
                for index in 0..<count {
                    let distance = jumpTables.start[first + header + (index + 1) * entry]
                    targets.append(instruction.start + Int(distance))
                }
            default: break
            }
        }
        return targets
    }

    private func text(of kind: JSOperandKind, _ word: Int32, at start: Int) -> String {
        switch kind {
        case .source, .destination, .update, .window, .pair:
            switch Self.value(ofOperand: word) {
            case Self.thisRegister?: return "this"
            case Self.functionRegister?: return "function"
            case let index?: return "r\(index)"
            case nil: return "invalid \(word)"
            }
        case .constant, .number:
            guard let value = constant(ofOperand: word) else { return "invalid \(word)" }
            if case .string(let text) = value { return "\"\(text.text)\"" }
            return value.description
        case .jump, .backJump: return "-> \(start + Int(word))"
        case .table: return "table \(word)"
        case .cost: return "\(word) steps"
        case .count: return "\(word)"
        case .arguments: return "\(word) arguments"
        case .name:
            return names.holds(word) ? ".\(names[word].pointee.text.text)" : "invalid \(word)"
        case .property: return text(ofIndex: word, "property", in: properties)
        case .plan: return text(ofIndex: word, "plan", in: plans)
        case .function: return text(ofIndex: word, "function", in: functions)
        case .pattern: return text(ofIndex: word, "pattern", in: patterns)
        case .expression: return text(ofIndex: word, "expression", in: expressions)
        case .template: return text(ofIndex: word, "template", in: templates)
        case .block: return text(ofIndex: word, "block", in: blocks)
        case .variable:
            guard let index = variables.index(ofDistance: word) else { return "invalid \(word)" }
            return variables.start[index].identifier.name
        case .readCache: return text(ofDistance: word, "read", in: readCaches)
        case .writeCache: return text(ofDistance: word, "write", in: writeCaches)
        }
    }

    private func text<Element>(ofIndex word: Int32, _ kind: String, in table: JSCodeTable<Element>) -> String
    {
        table.holds(word) ? "\(kind) \(word)" : "invalid \(word)"
    }

    private func text<Element>(ofDistance word: Int32, _ kind: String, in table: JSCodeTable<Element>)
        -> String
    {
        table.index(ofDistance: word).map { "\(kind) \($0)" } ?? "invalid \(word)"
    }

    private func constant(ofOperand word: Int32) -> JSValue? {
        guard let index = Self.value(ofOperand: word), index >= 0, index < constantCount else { return nil }
        return constants[index]
    }

    // MARK: Verification

    /// The first way in which the code breaks a rule that running it relies on, or nil. Running it
    /// checks none of them.
    var defect: String? {
        guard parameterCount >= 0, parameterCount <= registerCount else {
            return "\(parameterCount) parameters do not fit \(registerCount) registers"
        }
        for index in 0..<constantCount {
            if case .object = constants[index] { return "constant \(index) is an object" }
        }
        var starts = [Bool](repeating: false, count: wordCount)
        var jumps: [(start: Int, target: Int)] = []
        var word = 0
        var continues = true
        while word < wordCount {
            guard let instruction = instruction(at: word) else {
                return "word \(word) does not start an instruction"
            }
            starts[word] = true
            for (index, operand) in instruction.operands.enumerated() {
                if let defect = defect(of: operand.kind, operand.word) {
                    return "word \(word): operand \(index) of \(instruction.opcode) \(defect)"
                }
                switch operand.kind {
                case .table where targets(of: instruction) == nil:
                    return "word \(word): the table of \(instruction.opcode) is not complete"
                case .window:
                    var count = Int(words[word + index + 2])
                    if instruction.opcode.format.operands[index + 1] == .arguments {
                        count -= Self.functionRegister
                        // A function moves its value to the caller before it ends its own registers,
                        // which start with the arguments.
                        if let first = instruction.operands.first, first.kind == .destination,
                            Self.value(ofOperand: first.word)! >= Self.value(ofOperand: operand.word)! + 2
                        {
                            return "word \(word): the value of \(instruction.opcode) replaces an argument"
                        }
                    }
                    if Self.value(ofOperand: operand.word)! + count > registerCount {
                        return "word \(word): the window of \(instruction.opcode) ends after the registers"
                    }
                case .count
                where instruction.opcode.stopsFunction
                    && (Int(operand.word) > registerCount || !instruction.keepsOperands):
                    return "word \(word): \(instruction.opcode) keeps registers behind the last one"
                case .plan where plans[operand.word].pointee.count != Int(words[word + index]):
                    return "word \(word): the window of \(instruction.opcode) does not fit its plan"
                default: break
                }
            }
            for target in targets(of: instruction) ?? [] {
                // A table has no order, so only the operands of the instruction have a direction.
                if instruction.opcode.format.operands.contains(.table), target <= word {
                    return "word \(word): \(instruction.opcode) does not jump forward"
                }
                jumps.append((word, target))
            }
            continues = instruction.opcode.format.continues
            word = instruction.end
        }
        if continues { return "the code runs past its end" }
        for jump in jumps where !starts.indices.contains(jump.target) || !starts[jump.target] {
            return "word \(jump.start): the target \(jump.target) is not an instruction"
        }
        for index in 0..<handlers.count {
            let handler = handlers.start[index]
            let (start, end, target) = (Int(handler.start), Int(handler.end), Int(handler.target))
            guard starts.indices.contains(start), starts[start], start < end,
                end == wordCount || starts.indices.contains(end) && starts[end]
            else { return "handler \(index): its range does not hold whole instructions" }
            let registers = handler.kind == .catch ? JSOperandKind.destination : .pair
            if let defect = defect(of: registers, handler.register) {
                return "handler \(index): its register \(defect)"
            }
            guard handler.kind != .close else { continue }
            guard starts.indices.contains(target), starts[target] else {
                return "handler \(index): the target \(target) is not an instruction"
            }
            if start < target, target < end { return "handler \(index): the target is in its range" }
        }
        return scopeDefect
    }

    /// Every way to an instruction has to lead there with the same number of records entered. The rest of
    /// the code is known to be correct.
    private var scopeDefect: String? {
        var depths = [Int?](repeating: nil, count: wordCount)
        // The record of the function is entered before the first instruction.
        let outer = environment == nil ? 0 : 1
        for index in 0..<handlers.count where handlers.start[index].kind != .close {
            let handler = handlers.start[index]
            let depth = Int(handler.scopeDepth) - outer
            if depth < 0 { return "handler \(index): leaves the record of the function" }
            if let known = depths[Int(handler.target)], known != depth {
                return "word \(handler.target): runs in \(known) or in \(depth) records"
            }
            depths[Int(handler.target)] = depth
        }
        // The records behind the last instruction, or nil if the next one cannot run after it.
        var current: Int? = 0
        var word = 0
        while word < wordCount, let instruction = instruction(at: word) {
            if let current, let known = depths[word], known != current {
                return "word \(word): runs in \(known) or in \(current) records"
            }
            guard var depth = current ?? depths[word] else {
                word = instruction.end
                continue
            }
            depths[word] = depth
            for target in targets(of: instruction) ?? [] {
                if let known = depths[target], known != depth {
                    return "word \(target): runs in \(known) or in \(depth) records"
                }
                depths[target] = depth
            }
            switch instruction.opcode {
            case .pushScope, .pushWith: depth += 1
            case .popScope, .copyScope:
                if depth == 0 { return "word \(word): \(instruction.opcode) has no record" }
                if instruction.opcode == .popScope { depth -= 1 }
            default: break
            }
            current = instruction.opcode.format.continues ? depth : nil
            word = instruction.end
        }
        return nil
    }

    private func defect(of kind: JSOperandKind, _ word: Int32) -> String? {
        switch kind {
        case .source, .destination, .update:
            // Calls rely on the function in its register to keep the code alive.
            let first = kind == .source ? Self.functionRegister : Self.thisRegister
            guard let index = Self.value(ofOperand: word), index >= first, index < registerCount else {
                return "is not a register it can use"
            }
        case .constant, .number:
            guard let value = constant(ofOperand: word) else { return "is not a constant" }
            if kind == .number {
                guard case .number = value else { return "is not a number" }
            }
        case .jump: if word <= 0 { return "does not jump forward" }
        case .backJump: if word > 0 { return "does not jump back" }
        case .cost: if word <= 0 { return "charges nothing" }
        case .window:
            guard let index = Self.value(ofOperand: word), index >= 0, index <= registerCount else {
                return "is not a register it can use"
            }
        case .pair:
            guard let index = Self.value(ofOperand: word), index >= 0, index + 1 < registerCount else {
                return "is not two registers it can use"
            }
        // The instruction says how to read its table.
        case .table: break
        case .count, .arguments: if word < 0 { return "is negative" }
        case .name: if !names.holds(word) { return "is not a name" }
        case .property: if !properties.holds(word) { return "is not a property" }
        case .plan: if !plans.holds(word) { return "is not a plan" }
        case .function: if !functions.holds(word) { return "is not a function" }
        case .pattern: if !patterns.holds(word) { return "is not a pattern" }
        case .expression: if !expressions.holds(word) { return "is not an expression" }
        case .template: if !templates.holds(word) { return "is not a template" }
        case .block: if !blocks.holds(word) { return "is not a block" }
        case .variable: if variables.index(ofDistance: word) == nil { return "is not a variable" }
        case .readCache: if readCaches.index(ofDistance: word) == nil { return "is not a cache" }
        case .writeCache: if writeCaches.index(ofDistance: word) == nil { return "is not a cache" }
        }
        return nil
    }
}

extension JSInstruction {
    /// Whether the operands of an instruction that stops the function are in the registers it keeps.
    fileprivate var keepsOperands: Bool {
        guard let live = operands.first(where: { $0.kind == .count })?.word else { return true }
        return operands.allSatisfy { kind, word in
            guard let index = JSBytecode.value(ofOperand: word) else { return true }
            return switch kind {
            case .update: index < live
            case .pair: index + 1 < live
            default: true
            }
        }
    }
}

extension JSOpcode {
    /// Whether the function can go on at the instruction after its frame has ended.
    fileprivate var stopsFunction: Bool {
        switch self {
        case .createGenerator, .yield, .yieldStar, .yieldAsync, .await: true
        default: false
        }
    }
}

extension JSCodeTable {
    fileprivate func holds(_ index: Int32) -> Bool { index >= 0 && index < count }

    /// The element at a distance in bytes, or nil if none starts there.
    fileprivate func index(ofDistance distance: Int32) -> Int? {
        let (index, rest) = Int(distance).quotientAndRemainder(dividingBy: MemoryLayout<Element>.stride)
        return rest == 0 && index >= 0 && index < count ? index : nil
    }
}
