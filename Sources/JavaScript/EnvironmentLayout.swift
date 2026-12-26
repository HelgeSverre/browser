/// The bindings that an environment record of compiled code starts with.
///
/// Every record of one layout starts with the same names in the same slots, which it shares with the
/// layout. A reference that has found the slot in one record reads it in every other without comparing
/// the name again.
final class JSEnvironmentLayout {
    /// The bindings before any code of the scope has run.
    private(set) var bindings = JSBindings()
    /// The private names of a class body, which each record creates anew.
    let privateNames: [PrivateName]

    struct PrivateName {
        let text: String
        let identifier: JSIdentifier

        init(_ text: String) {
            self.text = text
            identifier = JSIdentifier(privateName: text)
        }
    }

    /// `variables` and `functions` start as `undefined`, `lexicals` without a value.
    init(
        variables: [JSIdentifier] = [],
        lexicals: [JSLexicalName] = [],
        functions: [String] = [],
        privateNames: [String] = []
    ) {
        self.privateNames = privateNames.map(PrivateName.init)
        for name in self.privateNames {
            bindings[name.identifier] = JSScope.Binding(value: .undefined, initialized: false, mutable: false)
        }
        for identifier in variables where !bindings.contains(identifier) {
            bindings[identifier] = JSScope.Binding(value: .undefined)
        }
        for lexical in lexicals where bindings[lexical.name] == nil {
            bindings[lexical.name] = JSScope.Binding(
                value: .undefined,
                initialized: false,
                mutable: !lexical.isConstant,
                lexical: true
            )
        }
        for name in functions where bindings[name] == nil {
            bindings[name] = JSScope.Binding(value: .undefined)
        }
        bindings.fix()
    }
}

/// The bindings of a block that closures can reach.
struct JSBlockEnvironment {
    let names: JSEnvironmentLayout
    let layout: JSLayoutToken
    /// Whether the variables of a function live here, as in the body of one with parameter expressions.
    var holdsVariables = false
}

extension JSInterpreter {
    @inline(never)
    func makeScope(_ environment: JSBlockEnvironment, parent: JSScope) -> JSScope {
        let scope = makeScope(parent: parent)
        setStaticLayout(scope, environment.layout)
        scope.install(environment.names)
        if environment.holdsVariables {
            scope.isVarScope = true
            scope.varScopeRaw = scope.reference
        }
        return scope
    }
}
