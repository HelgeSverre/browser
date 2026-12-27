/// Per-interpreter bounded cache of parsed dynamic functions (`new Function`,
/// `new AsyncFunction`, `new AsyncGeneratorFunction`) and `eval` sources.
///
/// Entries are owned exclusively by one `JSInterpreter` so compiled bytecode,
/// inline caches, and reusable scopes never cross realm/context boundaries.
/// Callers must skip caching sources that contain tagged templates, since
/// ECMA-262 `GetTemplateObject` keys template arrays per Parse Node.
final class DynamicCodeCache {
    struct ReferrerKey: Hashable {
        let isModule: Bool
        let name: String?
        let hostDefined: Int?

        init?(_ referrer: JSDynamicImportReferrer?) {
            guard let referrer else { return nil }
            switch referrer {
            case .script(let name, let hostDefined):
                self.isModule = false
                self.name = name
                self.hostDefined = hostDefined
            case .module(let name):
                self.isModule = true
                self.name = name
                self.hostDefined = nil
            }
        }
    }

    struct FunctionKey: Hashable {
        let parameters: String
        let body: String
        let isAsync: Bool
        let isGenerator: Bool
        let referrer: ReferrerKey?
    }

    struct EvalKey: Hashable {
        let source: JSString
        let strict: Bool
        let isDirect: Bool
        let allowsNewTarget: Bool
        let allowsSuperProperty: Bool
        let allowsSuperCall: Bool
        let forbidsArguments: Bool
        let referrer: ReferrerKey?
    }

    final class EvalEntry {
        let program: JSProgramNode
        var indirectNode: JSFunctionNode?
        var indirectSeen = false
        var indirectPrepared = false
        let byteCount: Int

        init(program: JSProgramNode, byteCount: Int) {
            self.program = program
            self.byteCount = byteCount
        }
    }

    private struct FunctionEntry {
        let node: JSFunctionNode
        let byteCount: Int
    }

    /// Per-bucket entry and source-byte bounds. Entries larger than
    /// `maximumEntryBytes` are parsed uncached rather than rejected.
    static let maximumEntries = 256
    static let maximumTotalBytes = 512 * 1024
    static let maximumEntryBytes = 64 * 1024

    private var functions: [FunctionKey: FunctionEntry] = [:]
    private var functionOrder: [FunctionKey?] = []
    private var functionHead = 0
    private var functionBytes = 0

    private var evals: [EvalKey: EvalEntry] = [:]
    private var evalOrder: [EvalKey?] = []
    private var evalHead = 0
    private var evalBytes = 0

    func function(for key: FunctionKey) -> JSFunctionNode? {
        functions[key]?.node
    }

    func storeFunction(_ node: JSFunctionNode, for key: FunctionKey, byteCount: Int) {
        guard byteCount <= Self.maximumEntryBytes, functions[key] == nil else { return }
        while functions.count >= Self.maximumEntries || functionBytes + byteCount > Self.maximumTotalBytes,
            functionHead < functionOrder.count
        {
            let evicted = functionOrder[functionHead]
            functionOrder[functionHead] = nil
            functionHead += 1
            if let evicted, let entry = functions.removeValue(forKey: evicted) {
                functionBytes -= entry.byteCount
            }
        }
        compactQueue(&functionOrder, head: &functionHead)
        functions[key] = FunctionEntry(node: node, byteCount: byteCount)
        functionOrder.append(key)
        functionBytes += byteCount
    }

    func evalEntry(for key: EvalKey) -> EvalEntry? {
        evals[key]
    }

    func storeEval(_ entry: EvalEntry, for key: EvalKey) {
        guard entry.byteCount <= Self.maximumEntryBytes, evals[key] == nil else { return }
        while evals.count >= Self.maximumEntries || evalBytes + entry.byteCount > Self.maximumTotalBytes,
            evalHead < evalOrder.count
        {
            let evicted = evalOrder[evalHead]
            evalOrder[evalHead] = nil
            evalHead += 1
            if let evicted, let removed = evals.removeValue(forKey: evicted) {
                evalBytes -= removed.byteCount
            }
        }
        compactQueue(&evalOrder, head: &evalHead)
        evals[key] = entry
        evalOrder.append(key)
        evalBytes += entry.byteCount
    }

    func clear() {
        functions.removeAll(keepingCapacity: false)
        functionOrder.removeAll(keepingCapacity: false)
        functionHead = 0
        functionBytes = 0
        evals.removeAll(keepingCapacity: false)
        evalOrder.removeAll(keepingCapacity: false)
        evalHead = 0
        evalBytes = 0
    }

    private func compactQueue<Key>(_ queue: inout [Key?], head: inout Int) {
        guard head > 0, head * 2 >= queue.count else { return }
        queue.removeFirst(head)
        head = 0
    }
}
