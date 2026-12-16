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
        let specifier = try moduleSpecifier()
        try consumeSemicolon()
        for (name, local) in bindings {
            try declareLexical(local, isConstant: true)
            moduleImports.append(.init(specifier: specifier, importedName: name, localName: local))
        }
        moduleRequests.append(specifier)
        return .empty
    }

    private func exportDeclaration() throws -> JSStatement {
        if consume("*") {
            if consumeContextual("as") {
                let name = try moduleName()
                try expectContextual("from")
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                moduleExports.append(
                    .indirect(exportedName: name, specifier: specifier, importedName: .namespace)
                )
                moduleRequests.append(specifier)
            } else {
                try expectContextual("from")
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                moduleExports.append(.all(specifier: specifier))
                moduleRequests.append(specifier)
            }
            return .empty
        }
        if consume("{") {
            var names: [(String, String)] = []
            while !consume("}") {
                let local = try moduleName()
                let exported = consumeContextual("as") ? try moduleName() : local
                names.append((local, exported))
                if !isPunctuator("}") { try expect(",") }
            }
            if consumeContextual("from") {
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                for (local, exported) in names {
                    moduleExports.append(
                        .indirect(exportedName: exported, specifier: specifier, importedName: .named(local))
                    )
                }
                moduleRequests.append(specifier)
            } else {
                try consumeSemicolon()
                for (local, exported) in names {
                    moduleExports.append(.local(exportedName: exported, localName: local))
                }
            }
            return .empty
        }
        let isDefault = consumeKeyword("default")
        if isDefault, !hasNamedDefaultDeclaration {
            try declareLexical("*default*", isConstant: true)
            let value = try assignment()
            value.inferName("default")
            try consumeSemicolon()
            moduleExports.append(.local(exportedName: "default", localName: "*default*"))
            return .moduleDefault(value)
        }
        let statement: JSStatement
        switch current.kind {
        case .keyword("var"): statement = try variableStatement(.var)
        case .keyword("const"): statement = try variableStatement(.const)
        case .identifier("let") where isLetDeclaration(): statement = try variableStatement(.let)
        case .keyword("function"): statement = try functionDeclaration(.list)
        case .identifier("async") where peek() == .keyword("function") && !tokens[index + 1].newlineBefore:
            advance()
            statement = try functionDeclaration(.list, isAsync: true)
        case .keyword("class"): statement = try classDeclaration()
        default: throw JSSyntaxFailure("expected export declaration")
        }
        for name in exportedNames(of: statement) {
            moduleExports.append(.local(exportedName: isDefault ? "default" : name, localName: name))
        }
        return statement
    }

    private var hasNamedDefaultDeclaration: Bool {
        let first: JSToken.Kind
        switch current.kind {
        case .keyword("class"), .keyword("function"):
            first = peek()
        case .identifier("async") where peek() == .keyword("function") && !tokens[index + 1].newlineBefore:
            first = peek(2)
        default: return false
        }
        if case .identifier = first { return true }
        return false
    }

    private func exportedNames(of statement: JSStatement) -> [String] {
        switch statement {
        case .variable(_, let declarations): declarations.flatMap { $0.pattern?.boundNames ?? [$0.name] }
        case .function(let node): node.name.map { [$0] } ?? []
        case .classDeclaration(let node): node.name.map { [$0] } ?? []
        default: []
        }
    }

    private func moduleName() throws -> String {
        switch current.kind {
        case .identifier(let name), .keyword(let name), .string(let name):
            advance()
            return name
        default: throw JSSyntaxFailure("expected module export name")
        }
    }

    private func moduleSpecifier() throws -> String {
        guard case .string(let value) = current.kind else {
            throw JSSyntaxFailure("expected module specifier")
        }
        advance()
        return value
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
