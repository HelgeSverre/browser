import JavaScript
import WebAssembly

extension WebAssemblyMemoryInstance.FixedView: JSArrayBufferBacking {}

/// Each memory wrapper keeps the identity of its ArrayBuffer until the next successful grow.
package final class MemoryBuffer {
    package let memory: WebAssemblyMemoryInstance
    private var cached: JSValue?

    package init(_ memory: WebAssemblyMemoryInstance) {
        self.memory = memory
    }

    package static func executionLimits(in context: JSContext) -> WebAssemblyExecutionLimits {
        var limits = WebAssemblyExecutionLimits()
        let pages = context.maximumBufferSourceByteLength / WebAssemblyMemoryInstance.pageSize
        limits.maximumMemoryPages = min(limits.maximumMemoryPages, pages)
        return limits
    }

    package func buffer(in context: JSContext) throws -> JSValue {
        let value = try context.makeArrayBuffer(sharing: memory.fixedView(), reusing: cached)
        cached = value
        return value
    }
}
