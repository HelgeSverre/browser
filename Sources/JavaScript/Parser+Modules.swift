extension JSParser {
    func moduleDeclaration() throws -> JSStatement {
        if consumeKeyword("import") { return try importDeclaration() }
        guard consumeKeyword("export") else { throw JSSyntaxFailure("expected 'export'") }
        return try exportDeclaration()
    }

    private func importDeclaration() throws -> JSStatement {
        if case .string(let specifier) = current.kind {
            advance()
            try consumeSemicolon()
            topModuleRequests(specifier)
            return .empty
        }
        var entries: [(JSImportName, String)] = []
        if case .identifier = current.kind {
            entries.append((.named("default"), try bindingIdentifier()))
            if !consume(",") {
                try expectContextual("from")
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                for (name, local) in entries {
                    try declareLexical(local, isConstant: true)
                    topModuleImports(
                        JSImportEntry(specifier: specifier, importedName: name, localName: local)
                    )
                }
                topModuleRequests(specifier)
                return .empty
            }
            guard isPunctuator("*") || isPunctuator("{") else {
                throw JSSyntaxFailure("expected named or namespace import")
            }
        }
        if consume("*") {
            try expectContextual("as")
            entries.append((.namespace, try bindingIdentifier()))
        } else if consume("{") {
            while !consume("}") {
                let imported = try moduleName()
                let local = consumeContextual("as") ? try bindingIdentifier() : imported
                entries.append((.named(imported), local))
                if !isPunctuator("}") { try expect(",") }
            }
        } else {
            throw JSSyntaxFailure("expected import clause")
        }
        try expectContextual("from")
        let specifier = try moduleSpecifier()
        try consumeSemicolon()
        for (name, local) in entries {
            try declareLexical(local, isConstant: true)
            topModuleImports(JSImportEntry(specifier: specifier, importedName: name, localName: local))
        }
        topModuleRequests(specifier)
        return .empty
    }

    private func exportDeclaration() throws -> JSStatement {
        if consume("*") {
            if consumeContextual("as") {
                let name = try moduleName()
                try expectContextual("from")
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                topModuleExports(
                    .indirect(exportedName: name, specifier: specifier, importedName: .namespace)
                )
                topModuleRequests(specifier)
            } else {
                try expectContextual("from")
                let specifier = try moduleSpecifier()
                try consumeSemicolon()
                topModuleExports(.all(specifier: specifier))
                topModuleRequests(specifier)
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
                    topModuleExports(
                        .indirect(exportedName: exported, specifier: specifier, importedName: .named(local))
                    )
                }
                topModuleRequests(specifier)
            } else {
                try consumeSemicolon()
                for (local, exported) in names {
                    topModuleExports(.local(exportedName: exported, localName: local))
                }
            }
            return .empty
        }
        if consumeKeyword("default") {
            let value = try assignment()
            try consumeSemicolon()
            topModuleExports(.local(exportedName: "default", localName: "*default*"))
            return .moduleDefault(value)
        }
        let statement: JSStatement
        switch current.kind {
        case .keyword("var"): statement = try variableStatement(.var)
        case .keyword("const"): statement = try variableStatement(.const)
        case .identifier("let") where isLetDeclaration(): statement = try variableStatement(.let)
        case .keyword("function"): statement = try functionDeclaration(.list)
        case .keyword("class"): statement = try classDeclaration()
        default: throw JSSyntaxFailure("expected export declaration")
        }
        for name in exportedNames(of: statement) {
            topModuleExports(.local(exportedName: name, localName: name))
        }
        return statement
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
        case .identifier(let name), .keyword(let name):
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
    private func topModuleImports(_ entry: JSImportEntry) { moduleImports.append(entry) }
    private func topModuleExports(_ entry: JSExportEntry) { moduleExports.append(entry) }
    private func topModuleRequests(_ specifier: String) { moduleRequests.append(specifier) }
}
