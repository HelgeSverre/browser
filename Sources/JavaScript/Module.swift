import Foundation

enum JSImportName: Equatable {
    case named(String)
    case namespace
}

struct JSImportEntry: Equatable {
    let specifier: String
    let importedName: JSImportName
    let localName: String
}

enum JSExportEntry: Equatable {
    case local(exportedName: String, localName: String)
    case indirect(exportedName: String, specifier: String, importedName: JSImportName)
    case all(specifier: String)
}

/// Parsed ECMAScript module source. The embedding host owns the identity and resolves its requests.
package final class JSModuleRecord {
    package let requestedSpecifiers: [String]
    fileprivate let program: JSProgramNode
    fileprivate let imports: [JSImportEntry]
    fileprivate let exports: [JSExportEntry]
    fileprivate let importMeta: JSObject
    fileprivate weak var context: JSContext?

    init(
        program: JSProgramNode,
        requestedSpecifiers: [String],
        imports: [JSImportEntry],
        exports: [JSExportEntry],
        importMeta: JSObject,
        context: JSContext
    ) {
        self.program = program
        self.requestedSpecifiers = requestedSpecifiers
        self.imports = imports
        self.exports = exports
        self.importMeta = importMeta
        self.context = context
    }
}
