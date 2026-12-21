/// Operand stacks, globals, tables and host wrappers hold rooted handles.
/// Fields only retain storage nodes. When a root or edge disappears, trial
/// deletion identifies cycles with no path from a remaining root.
public final class WebAssemblyGCObject: Equatable {
    private let node: Node
    var types: [GCType] { node.types }
    var index: UInt32 { node.index }
    var count: Int { node.count }

    convenience init(types: [GCType], index: UInt32, values: [WebAssemblyValue], count: Int? = nil) {
        self.init(Node(types, index, values, count))
    }
    private init(_ node: Node) {
        self.node = node
        node.root = self
    }
    deinit {
        node.root = nil
        node.collect()
    }
    public static func == (lhs: WebAssemblyGCObject, rhs: WebAssemblyGCObject) -> Bool { lhs === rhs }

    subscript(i: Int) -> WebAssemblyValue {
        get { node.read(i).value }
        set { node.write(i, newValue) }
    }
    func check(_ start: Int, _ size: Int = 1) throws {
        try checkRange(start, count: size, size: count, trap: .arrayOutOfBounds)
    }

    private enum Slot {
        case plain(WebAssemblyValue)
        case edge(Node, external: Bool)
        init(_ value: WebAssemblyValue) {
            switch value {
            case .gc(let object?): self = .edge(object.node, external: false)
            case .external(let ref?):
                if let object = ref.payload as? WebAssemblyGCObject {
                    self = .edge(object.node, external: true)
                } else {
                    self = .plain(value)
                }
            default: self = .plain(value)
            }
            target?.incoming += 1
        }
        var value: WebAssemblyValue {
            switch self {
            case .plain(let value): return value
            case .edge(let node, let external):
                let handle = node.root ?? WebAssemblyGCObject(node)
                return external ? .external(.init(payload: handle)) : .gc(handle)
            }
        }
        var target: Node? {
            if case .edge(let node, _) = self { return node }
            return nil
        }
    }

    private final class Node {
        weak var root: WebAssemblyGCObject?
        var incoming = 0
        let types: [GCType]
        let index: UInt32
        let count: Int
        private var fields: [Slot] = []
        // Uniform arrays can represent their full unsigned length without a
        // contiguous allocation. A dictionary records only the replaced elements.
        private var repeated: Slot?
        private var writes: [Int: Slot] = [:]
        init(_ types: [GCType], _ index: UInt32, _ values: [WebAssemblyValue], _ size: Int?) {
            self.types = types
            self.index = index
            count = size ?? values.count
            if let size {
                if size > 0 { repeated = Slot(values[0]) }
            } else {
                fields = values.map(Slot.init)
            }
        }
        func read(_ i: Int) -> Slot {
            if fields.isEmpty { return writes[i] ?? repeated! }
            return fields[i]
        }
        func write(_ i: Int, _ value: WebAssemblyValue) {
            let slot = Slot(value)
            let old: Slot?
            if fields.isEmpty {
                old = writes.updateValue(slot, forKey: i)
                if writes.count == count, let initial = repeated {
                    repeated = nil
                    initial.target?.unlink()
                }
            } else {
                old = fields[i]
                fields[i] = slot
            }
            old?.target?.unlink()
        }
        private func unlink() {
            incoming -= 1
            collect()
        }
        private func edges(_ visit: (Node) -> Void) {
            if let child = repeated?.target { visit(child) }
            for field in fields { if let child = field.target { visit(child) } }
            for field in writes.values { if let child = field.target { visit(child) } }
        }
        func collect() {
            guard root == nil else { return }
            // Each candidate starts with its incoming count. Subtract internal
            // edges once, then trace from external edges and rooted handles.
            var remaining = [ObjectIdentifier(self): incoming]
            var candidates = [self]
            var i = 0
            while i < candidates.count {
                candidates[i].edges { child in
                    let id = ObjectIdentifier(child)
                    if remaining[id] == nil {
                        candidates.append(child)
                        remaining[id] = child.incoming
                    }
                    remaining[id]! -= 1
                }
                i += 1
            }
            var live = candidates.filter { $0.root != nil || remaining[ObjectIdentifier($0)]! > 0 }
            while let item = live.popLast() {
                if remaining.removeValue(forKey: ObjectIdentifier(item)) != nil {
                    item.edges { live.append($0) }
                }
            }
            // Keep the nodes alive until every dead edge has been severed.
            // This also avoids recursive destruction of long linked lists.
            for item in candidates where remaining[ObjectIdentifier(item)] != nil {
                item.edges { $0.incoming -= 1 }
                item.fields = []
                item.repeated = nil
                item.writes = [:]
            }
        }
    }
}
