import Interface
import Web

extension ConsoleFeed {
    /// The feed of a document's console in the engine. `viewport` shows that document: it runs
    /// what the prompt sends and takes what the run changed, as it does for the document's own tasks.
    ///
    /// The engine refuses a console or a value of a document that is gone, so a feed kept past
    /// its document answers with nothing.
    @MainActor
    init(_ console: PageConsole, viewport: Viewport) {
        let content = viewport.content
        self.init(
            snapshot: { console.snapshot.map(ConsoleMessage.init) },
            updates: { console.updates() },
            clear: { console.clear() },
            evaluate: { [weak viewport] source in
                await viewport?.evaluate(source, in: console)
            },
            expand: { handle in
                guard let handle = handle.base(as: PageConsole.Handle.self) else { return nil }
                return await content.expandConsole(handle)?.map(ConsoleMessage.Property.init)
            },
            complete: { expression in
                await content.completeConsole(expression, in: console).map {
                    PromptCompletion($0.name, kind: $0.kind.rawValue)
                }
            }
        )
    }
}

extension ConsoleMessage {
    /// An entry of the engine's console, field for field.
    init(_ entry: PageConsole.Entry) {
        self.init(
            id: entry.id,
            level: Level(entry.level),
            origin: Origin(entry.origin),
            text: entry.text,
            category: Category(entry.category),
            position: entry.position.map(Position.init),
            frames: entry.frames.map(Frame.init),
            errorClass: entry.errorClass,
            message: entry.message,
            offset: entry.offset,
            network: entry.network.map(NetworkFailure.init),
            preview: entry.preview.map(Preview.init)
        )
    }
}

extension ConsoleMessage.Level {
    fileprivate init(_ level: PageConsole.Level) {
        self =
            switch level {
            case .log: .log
            case .info: .info
            case .debug: .debug
            case .warn: .warn
            case .error: .error
            }
    }
}

extension ConsoleMessage.Origin {
    fileprivate init(_ origin: PageConsole.Origin) {
        self =
            switch origin {
            case .console: .console
            case .exception: .exception
            case .diagnostic: .diagnostic
            case .input: .input
            case .result: .result
            }
    }
}

extension ConsoleMessage.Category {
    fileprivate init(_ category: PageConsole.Category) {
        self =
            switch category {
            case .js: .js
            case .css: .css
            case .html: .html
            case .layout: .layout
            case .network: .network
            }
    }
}

extension ConsoleMessage.Position {
    fileprivate init(_ position: PageConsole.Position) {
        self.init(
            address: position.address,
            resource: position.resource,
            line: position.line,
            // Columns count from one, so anything lower is a column the engine does not know.
            column: position.column > 0 ? position.column : nil
        )
    }
}

extension ConsoleMessage.Frame {
    fileprivate init(_ frame: PageConsole.Frame) {
        self.init(
            functionName: frame.functionName,
            position: frame.position.map(ConsoleMessage.Position.init)
        )
    }
}

extension ConsoleMessage.NetworkFailure {
    fileprivate init(_ failure: PageConsole.NetworkFailure) {
        self.init(method: failure.method, address: failure.address, status: failure.status)
    }
}

extension ConsoleMessage.Preview {
    fileprivate init(_ preview: PageConsole.Preview) {
        self.init(
            kind: Kind(preview.kind),
            text: preview.text,
            handle: preview.handle.map(ConsoleMessage.Handle.init),
            properties: preview.properties.map(ConsoleMessage.Property.init)
        )
    }
}

extension ConsoleMessage.Preview.Kind {
    fileprivate init(_ kind: PageConsole.Preview.Kind) {
        self =
            switch kind {
            case .undefined: .undefined
            case .null: .null
            case .boolean: .boolean
            case .number: .number
            case .bigint: .bigint
            case .string: .string
            case .symbol: .symbol
            case .function: .function
            case .array: .array
            case .object: .object
            case .element: .element
            case .error: .error
            case .proxy: .proxy
            case .accessor: .accessor
            }
    }
}

extension ConsoleMessage.Property {
    fileprivate init(_ property: PageConsole.Property) {
        self.init(name: property.name, value: ConsoleMessage.Preview(property.value))
    }
}
