extension JSParser {
    func moduleDeclaration() throws -> JSStatement {
        if consume(.import) { return try importDeclaration() }
        guard consume(.export) else { throw JSSyntaxFailure("expected 'export'") }
        return try exportDeclaration()
    }

    private func importDeclaration() throws -> JSStatement {
        var bindings: [(JSImportName, JSName)] = []
        if kind == .string {
            // A side-effect import has no local bindings or from-clause.
        } else {
            let hasDefault: Bool
            if kind == .identifier {
                bindings.append((.named("default"), try bindingIdentifier()))
                hasDefault = true
            } else {
                hasDefault = false
            }
            if !hasDefault || consume(.comma) {
                if consume(.star) {
                    try expectContextual(.as)
                    bindings.append((.namespace, try bindingIdentifier()))
                } else {
                    try expect(.leftBrace)
                    while !consume(.rightBrace) {
                        let token = current
                        let imported = try moduleName()
                        let local: JSName
                        if consumeContextual(.as) {
                            local = try bindingIdentifier()
                        } else {
                            guard token.kind == .identifier else {
                                throw JSSyntaxFailure("expected a local binding name after 'as'")
                            }
                            try checkIdentifier(token)
                            try checkBindingName(token.name)
                            local = token.name
                        }
                        bindings.append((.named(imported), local))
                        if kind != .rightBrace { try expect(.comma) }
                    }
                }
            }
            try expectContextual(.from)
        }
        let request = try moduleRequest()
        for (name, local) in bindings {
            try declareLexical(local, isConstant: true)
            moduleImports.append(.init(request: request, importedName: name, localName: names[local]))
        }
        return .empty
    }

    private func exportDeclaration() throws -> JSStatement {
        if consume(.star) {
            let name = consumeContextual(.as) ? try moduleName() : nil
            try expectContextual(.from)
            let request = try moduleRequest()
            if let name {
                moduleExports.append(
                    .indirect(exportedName: name, request: request, importedName: .namespace)
                )
            } else {
                moduleExports.append(.all(request: request))
            }
            return .empty
        }
        if consume(.leftBrace) {
            var names: [(local: String, exported: String, token: JSToken)] = []
            while !consume(.rightBrace) {
                let token = current
                let local = try moduleName()
                let exported = consumeContextual(.as) ? try moduleName() : local
                names.append((local, exported, token))
                if kind != .rightBrace { try expect(.comma) }
            }
            if consumeContextual(.from) {
                let request = try moduleRequest()
                for (local, exported, _) in names {
                    moduleExports.append(
                        .indirect(exportedName: exported, request: request, importedName: .named(local))
                    )
                }
            } else {
                try consumeSemicolon()
                for (local, exported, token) in names {
                    guard token.kind == .identifier else {
                        throw JSSyntaxFailure("a local export must reference an identifier")
                    }
                    try checkIdentifier(token)
                    moduleExports.append(.local(exportedName: exported, localName: local))
                }
            }
            return .empty
        }
        let isDefault = consume(.default)
        let statement: JSStatement
        switch kind {
        case .function: statement = try functionDeclaration(.list, isDefault: isDefault)
        case .identifier where startsAsyncFunction:
            statement = try functionDeclaration(.list, isAsync: true, isDefault: isDefault)
        case .class:
            if isDefault, peek().kind == .leftBrace || peek().kind == .extends {
                let start = current.range.lowerBound
                advance()
                guard let node = try classDefinition(start: start, name: nil) else { return .empty }
                return try defaultExport(.class(node))
            }
            statement = try classDeclaration()
        case _ where isDefault:
            let value = try assignment()
            try consumeSemicolon()
            return try defaultExport(value.tree)
        case .var: statement = try variableStatement(.var)
        case .const: statement = try variableStatement(.const)
        case .identifier where isLetDeclaration(): statement = try variableStatement(.let)
        default: throw JSSyntaxFailure("expected export declaration")
        }
        for name in exportedNames(of: statement) {
            moduleExports.append(.local(exportedName: isDefault ? "default" : name, localName: name))
        }
        return statement
    }

    private func defaultExport(_ value: JSExpression) throws -> JSStatement {
        try declareLexical(names.intern("*default*"), isConstant: true)
        value.inferName("default")
        moduleExports.append(.local(exportedName: "default", localName: "*default*"))
        return .moduleDefault(value)
    }

    private func exportedNames(of statement: JSStatement) -> [String] {
        switch statement {
        case .variable(_, let declarations): declarations.flatMap { $0.pattern?.boundNames ?? [$0.name] }
        case .function(let node): [node.declarationName]
        case .classDeclaration(let node): node.name.map { [$0] } ?? []
        default: []
        }
    }

    private func moduleName() throws -> String {
        if kind == .string {
            let name = try moduleString()
            guard name.isWellFormed else {
                throw JSSyntaxFailure("unpaired surrogate in module export name")
            }
            return name.text
        }
        return names[try propertyName()]
    }

    private func moduleString() throws -> JSString {
        guard kind == .string else { throw JSSyntaxFailure("expected string literal") }
        guard !current.legacyOctal else { throw JSSyntaxFailure("octal escape in strict mode code") }
        advance()
        return lexer.string(previous)
    }

    private func moduleRequest() throws -> JSModuleRequest {
        let specifier = try moduleString()
        var attributes: [JSModuleRequest.Attribute] = []
        if consume(.with) {
            try expect(.leftBrace)
            var keys: Set<JSString> = []
            while !consume(.rightBrace) {
                let key: JSString
                if kind == .string {
                    key = try moduleString()
                } else {
                    key = JSString(names[try propertyName()])
                }
                guard keys.insert(key).inserted else {
                    throw JSSyntaxFailure("duplicate import attribute '\(key)'")
                }
                try expect(.colon)
                attributes.append(.init(key: key, value: try moduleString()))
                if kind != .rightBrace { try expect(.comma) }
            }
            attributes.sort { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }
        }
        try consumeSemicolon()
        let request = JSModuleRequest(specifier: specifier, attributes: attributes)
        moduleRequests.append(request)
        return request
    }

    private func consumeContextual(_ word: JSKnownName) -> Bool {
        guard current.isWord(word) else { return false }
        advance()
        return true
    }

    private func expectContextual(_ word: JSKnownName) throws {
        guard consumeContextual(word) else { throw JSSyntaxFailure("expected '\(word)'") }
    }
}
