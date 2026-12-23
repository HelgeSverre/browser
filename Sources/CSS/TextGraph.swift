/// Text with parts that can occur more than once. Nested parts are expanded without recursion, and the
/// length is known before the text is built.
package struct CSSTextGraph {
    package enum Part {
        case text(String)
        /// The position of an earlier node.
        case node(Int)
    }

    private var nodes: [[Part]] = []
    /// The length of each node in UTF-8, or `Int.max` if it is longer than that.
    private var lengths: [Int] = []

    package init() {}

    package mutating func append(_ parts: [Part]) {
        lengths.append(
            parts.reduce(0) { length, part in
                let size =
                    switch part {
                    case .text(let text): text.utf8.count
                    case .node(let position): lengths[position]
                    }
                let (sum, overflow) = length.addingReportingOverflow(size)
                return overflow ? .max : sum
            }
        )
        nodes.append(parts)
    }

    /// The text of the last node, or nil if it is longer than `limit`. `checkpoint` is called for each
    /// part and can end the expansion with an error.
    package func text(limit: Int = .max, checkpoint: () throws -> Void = {}) rethrows -> String? {
        guard let length = lengths.last else { return "" }
        guard length <= limit else { return nil }
        var result = ""
        var stack = [(node: nodes.count - 1, next: 0)]
        while let (node, next) = stack.last {
            try checkpoint()
            guard next < nodes[node].count else {
                stack.removeLast()
                continue
            }
            stack[stack.count - 1].next += 1
            switch nodes[node][next] {
            case .text(let text): result += text
            case .node(let position): stack.append((position, 0))
            }
        }
        return result
    }
}
