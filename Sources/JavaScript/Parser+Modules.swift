extension JSParser {
    func moduleDeclaration() throws -> JSStatement {
        if consumeKeyword("import") { return try importDeclaration() }
        guard consumeKeyword("export") else { throw JSSyntaxFailure("expected 'export'") }
        return try exportDeclaration()
    }

    private func importDeclaration() throws -> JSStatement {
        var bindings: [(JSImportName, String)] = []
        if case .string = current.kind {
            // A side-effect import has no local bindings or from-clause.
        } else {
            let hasDefault: Bool
            if case .identifier = current.kind {
                bindings.append((.named("default"), try bindingIdentifier()))
                hasDefault = true
            } else {
                hasDefault = false
            }
            if !hasDefault || consume(",") {
                if consume("*") {
                    try expectContextual("as")
                    bindings.append((.namespace, try bindingIdentifier()))
                } else {
                    try expect("{")
                    while !consume("}") {
                        let token = current
                        let imported = try moduleName()
                        let local: String
                        if consumeContextual("as") {
                            local = try bindingIdentifier()
                        } else {
                            guard case .identifier = token.kind else {
                                throw JSSyntaxFailure("expected a local binding name after 'as'")
                            }
                            try checkIdentifier(imported, token: token)
                            try checkBindingName(imported)
                            local = imported
                        }
                        bindings.append((.named(imported), local))
                        if !isPunctuator("}") { try expect(",") }
                    }
                }
            }
            try expectContextual("from")
        }
        let request = try moduleRequest()
        for (name, local) in bindings {
            try declareLexical(local, isConstant: true)
            moduleImports.append(.init(request: request, importedName: name, localName: local))
        }
        return .empty
    }

    private func exportDeclaration() throws -> JSStatement {
        if consume("*") {
            let name = consumeContextual("as") ? try moduleName() : nil
            try expectContextual("from")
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
        if consume("{") {
            var names: [(local: String, exported: String, token: JSToken)] = []
            while !consume("}") {
                let token = current
                let local = try moduleName()
                let exported = consumeContextual("as") ? try moduleName() : local
                names.append((local, exported, token))
                if !isPunctuator("}") { try expect(",") }
            }
            if consumeContextual("from") {
                let request = try moduleRequest()
                for (local, exported, _) in names {
                    moduleExports.append(
                        .indirect(exportedName: exported, request: request, importedName: .named(local))
                    )
                }
            } else {
                try consumeSemicolon()
                for (local, exported, token) in names {
                    guard case .identifier = token.kind else {
                        throw JSSyntaxFailure("a local export must reference an identifier")
                    }
                    try checkIdentifier(local, token: token)
                    moduleExports.append(.local(exportedName: exported, localName: local))
                }
            }
            return .empty
        }
        let isDefault = consumeKeyword("default")
        let statement: JSStatement
        switch current.kind {
        case .keyword("function"): statement = try functionDeclaration(.list, isDefault: isDefault)
        case .identifier("async") where startsAsyncFunction:
            statement = try functionDeclaration(.list, isAsync: true, isDefault: isDefault)
        case .keyword("class"):
            if isDefault, peek() == .punctuator("{") || peek() == .keyword("extends") {
                let start = index
                advance()
                return try defaultExport(.class(classDefinition(start: start, name: nil)))
            }
            statement = try classDeclaration()
        case _ where isDefault:
            let value = try assignment()
            try consumeSemicolon()
            return try defaultExport(value)
        case .keyword("var"): statement = try variableStatement(.var)
        case .keyword("const"): statement = try variableStatement(.const)
        case .identifier("let") where isLetDeclaration(): statement = try variableStatement(.let)
        default: throw JSSyntaxFailure("expected export declaration")
        }
        for name in exportedNames(of: statement) {
            moduleExports.append(.local(exportedName: isDefault ? "default" : name, localName: name))
        }
        return statement
    }

    private func defaultExport(_ value: JSExpression) throws -> JSStatement {
        try declareLexical("*default*", isConstant: true)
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
        if case .string = current.kind {
            let name = try moduleString()
            guard name.isWellFormed else {
                throw JSSyntaxFailure("unpaired surrogate in module export name")
            }
            return name.text
        }
        return try propertyName()
    }

    private func moduleString() throws -> JSString {
        guard case .string(let value) = current.kind else {
            throw JSSyntaxFailure("expected string literal")
        }
        guard !current.legacyOctal else { throw JSSyntaxFailure("octal escape in strict mode code") }
        advance()
        return value
    }

    private func moduleRequest() throws -> JSModuleRequest {
        let specifier = try moduleString()
        var attributes: [JSModuleRequest.Attribute] = []
        if consumeKeyword("with") {
            try expect("{")
            var keys: Set<JSString> = []
            while !consume("}") {
                let key: JSString
                if case .string = current.kind {
                    key = try moduleString()
                } else {
                    key = JSString(try propertyName())
                }
                guard keys.insert(key).inserted else {
                    throw JSSyntaxFailure("duplicate import attribute '\(key)'")
                }
                try expect(":")
                attributes.append(.init(key: key, value: try moduleString()))
                if !isPunctuator("}") { try expect(",") }
            }
            attributes.sort { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }
        }
        try consumeSemicolon()
        let request = JSModuleRequest(specifier: specifier, attributes: attributes)
        moduleRequests.append(request)
        return request
    }

    private func consumeContextual(_ value: String) -> Bool {
        guard case .identifier(value) = current.kind, !current.escaped else { return false }
        advance()
        return true
    }

    private func expectContextual(_ value: String) throws {
        guard consumeContextual(value) else { throw JSSyntaxFailure("expected '\(value)'") }
    }
}
