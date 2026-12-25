extension JSBytecode {
    /// One line for each instruction, with the word it starts at.
    var disassembly: String {
        var lines: [String] = []
        var word = 0
        while let instruction = instruction(at: word) {
            let operands = instruction.operands.map { text(of: $0.kind, $0.word, in: instruction) }
            let opcode = "\(word): \(instruction.opcode)"
            lines.append(operands.isEmpty ? opcode : opcode + " " + operands.joined(separator: ", "))
            word = instruction.end
        }
        if word < wordCount { lines.append("\(word): invalid \(words[word])") }
        return lines.joined(separator: "\n")
    }

    private func text(of kind: JSOperandKind, _ word: Int32, in instruction: JSInstruction) -> String {
        switch kind {
        case .source, .destination, .update, .window:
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
        case .jump, .backJump: return "-> \(instruction.start + Int(word))"
        case .cost: return "\(word) steps"
        case .count: return "\(word)"
        case .name:
            return names.holds(word) ? ".\(names[word].pointee.text.text)" : "invalid \(word)"
        case .property: return text(ofIndex: word, "property", in: properties)
        case .plan: return text(ofIndex: word, "plan", in: plans)
        case .function: return text(ofIndex: word, "function", in: functions)
        case .pattern: return text(ofIndex: word, "pattern", in: patterns)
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
                case .jump, .backJump: jumps.append((word, word + Int(operand.word)))
                case .window:
                    let count = Int(words[word + index + 2])
                    if Self.value(ofOperand: operand.word)! + count > registerCount {
                        return "word \(word): the window of \(instruction.opcode) ends after the registers"
                    }
                case .plan where plans[operand.word].pointee.count != Int(words[word + index]):
                    return "word \(word): the window of \(instruction.opcode) does not fit its plan"
                default: break
                }
            }
            continues = instruction.opcode.format.continues
            word = instruction.end
        }
        if continues { return "the code runs past its end" }
        for jump in jumps where !starts.indices.contains(jump.target) || !starts[jump.target] {
            return "word \(jump.start): the target \(jump.target) is not an instruction"
        }
        return nil
    }

    private func defect(of kind: JSOperandKind, _ word: Int32) -> String? {
        switch kind {
        case .source, .destination, .update:
            // Calls rely on the function in its register to keep the code alive.
            let first = max(
                kind == .source ? Self.functionRegister : Self.thisRegister,
                -leadingRegisterCount
            )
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
        case .count: if word < 0 { return "is negative" }
        case .name: if !names.holds(word) { return "is not a name" }
        case .property: if !properties.holds(word) { return "is not a property" }
        case .plan: if !plans.holds(word) { return "is not a plan" }
        case .function: if !functions.holds(word) { return "is not a function" }
        case .pattern: if !patterns.holds(word) { return "is not a pattern" }
        case .readCache: if readCaches.index(ofDistance: word) == nil { return "is not a cache" }
        case .writeCache: if writeCaches.index(ofDistance: word) == nil { return "is not a cache" }
        }
        return nil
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
