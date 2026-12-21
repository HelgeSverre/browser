import JavaScript
import WebAssembly

/// Both engines evaluate the expression once, then call its result with no arguments.
struct ScriptWorkload: Sendable {
    let name: String
    let source: String
    let expected: Int
}

enum ScriptBenchmarks {
    /// A trial can reuse one realm across samples. Drop its cyclic intrinsics on teardown.
    private final class Realm {
        let context = JSContext()
        deinit { context.invalidate() }
    }

    static let shared = [
        ScriptWorkload(
            name: "js.sum",
            source: """
                (function () {
                    var sum = 0;
                    for (var i = 10000; i > 0; --i) sum += i;
                    return sum;
                })
                """,
            expected: 10_000 * 10_001 / 2
        ),
        ScriptWorkload(
            name: "js.typed-array",
            source: """
                (bytes => function () {
                    var sum = 0;
                    var key = bytes[0] === 0 ? 1 : 0;
                    for (var i = 0; i < 4096; ++i) {
                        bytes[i] = (i & 127) + key;
                        sum += bytes[i] - key;
                    }
                    return sum;
                })(new Uint8Array(4096))
                """,
            expected: 32 * 127 * 128 / 2
        ),
        // Each visit creates methods that capture the current node's bindings.
        // Heap numbering assigns the nodes consecutive values from 1 through 4095.
        ScriptWorkload(
            name: "js.tree-visitor",
            source: """
                (function () {
                    "use strict";
                    function visit(index, depth = 0) {
                        const node = {
                            value() { return index; },
                            left() { return visit(2 * index, depth + 1); },
                            right() { return visit(2 * index + 1, depth + 1); }
                        };
                        if (depth === 11) return node.value();
                        return node.value() + node.left() + node.right();
                    }
                    return visit(1);
                })
                """,
            expected: 4_095 * 4_096 / 2
        ),
        ScriptWorkload(
            name: "js.vec3-methods",
            source: """
                (function () {
                    "use strict";
                    function Vec3(x, y, z) {
                        this.x = x;
                        this.y = y;
                        this.z = z;
                    }
                    Vec3.prototype.addScaled = function (x, y, z) {
                        this.x += x;
                        this.y += y;
                        this.z += z;
                        return this;
                    };
                    Vec3.prototype.dot = function (x, y, z) {
                        return this.x * x + this.y * y + this.z * z;
                    };
                    const v = new Vec3(1, 2, 3);
                    let acc = 0;
                    for (let i = 0; i < 4000; i++) {
                        v.addScaled(1, 2, 3);
                        acc += v.dot(1, -1, 1);
                    }
                    return acc;
                })
                """,
            expected: 16_012_000
        ),
        ScriptWorkload(
            name: "js.mat4-transform",
            source: """
                (function () {
                    "use strict";
                    const count = 2048;
                    const src = new Float32Array(count * 3);
                    const dst = new Float32Array(count * 3);
                    for (let i = 0; i < count; i++) {
                        const o = i * 3;
                        src[o] = i & 15;
                        src[o + 1] = (i >> 4) & 15;
                        src[o + 2] = 1;
                    }
                    function project(idx, x, y, z) {
                        const o = idx * 3;
                        dst[o] = x * 2 + y + z;
                        dst[o + 1] = x + y * 2 - z;
                        dst[o + 2] = z * 3 + x - y;
                    }
                    let sum = 0;
                    for (let i = 0; i < count; i++) {
                        const o = i * 3;
                        project(i, src[o], src[o + 1], src[o + 2]);
                        sum += dst[o] + dst[o + 1] + dst[o + 2];
                    }
                    return sum;
                })
                """,
            expected: 98_304
        ),
        ScriptWorkload(
            name: "js.destructure-vec",
            source: """
                (function () {
                    "use strict";
                    const vec = { x: 3, y: 5, z: 7 };
                    const pair = [11, 13];
                    let total = 0;
                    for (let i = 0; i < 4000; i++) {
                        const { x, y, z } = vec;
                        const [a, b] = pair;
                        total += x + y + z + a + b;
                    }
                    return total;
                })
                """,
            expected: 156_000
        ),
    ]

    static func make() -> [Benchmark] {
        let scripts = shared.map { workload in
            Benchmark(workload.name) {
                let realm = Realm()
                let callback = try realm.context.callback(from: realm.context.evaluate(workload.source))
                return Trial {
                    try realm.context.invoke(callback)
                } check: { result in
                    guard case .number(let number) = result else { return false }
                    return number == Double(workload.expected)
                }
            }
        }
        return parsing() + scripts + [collectCycles()] + wasm()
    }

    private static func parsing() -> [Benchmark] {
        let functions = (0..<256).map {
            "export function scale\($0)(x) { return x * \($0) + 1; }"
        }
        let expressions = (0..<512).map {
            "emit([a,b,c,d,\($0),1,2,3,'text',true,null],a.b(c),d?c:a,b=>b+1);"
        }
        return [
            parseModule("js.parse-module", lines: functions),
            parseModule(
                "js.parse-expressions",
                lines: ["export function render(a,b,c,d,emit){"] + expressions + ["}"]
            ),
        ]
    }

    private static func parseModule(_ name: String, lines: [String]) -> Benchmark {
        let source = (["import 'start';"] + lines + ["import 'end';"]).joined(separator: "\n")
        return Benchmark(name, units: source.utf8.count, unit: "bytes") {
            let realm = Realm()
            let meta = JSObject()
            return Trial {
                try realm.context.parseModule(source, sourceName: "math.js", importMeta: meta)
            } check: {
                $0.requestedSpecifiers == ["start", "end"]
            }
        }
    }

    private static func collectCycles() -> Benchmark {
        // Stay below the automatic collection interval so setup leaves the cycles intact.
        let count = 2_048
        return Benchmark("js.collect-cycles", units: count, unit: "cycles") {
            let realm = Realm()
            let seed = try realm.context.evaluate(
                """
                const keep = { value: 17 };
                keep.self = keep;
                (function () {
                    for (var i = 0; i < \(count); ++i) {
                        var item = {};
                        item.self = item;
                    }
                })
                """
            )
            let callback = try realm.context.callback(from: seed)
            return Trial(before: { _ = try realm.context.invoke(callback) }) {
                realm.context.collectCycles()
            } check: { pass in
                guard pass.reclaimed >= count else { return false }
                return try realm.context.evaluate("keep.self === keep && keep.value === 17").isTruthy
            }
        }
    }

    private static func wasm() -> [Benchmark] {
        let functions = 512
        let bytes = sumModule(functions: functions)
        return [
            Benchmark("wasm.validate", units: bytes.count, unit: "bytes") {
                Trial {
                    try WebAssemblyModule(bytes: bytes).validate()
                } check: {
                    $0.functions.count == functions
                }
            },
            Benchmark("wasm.sum") {
                let instance = try WebAssemblyInstance(module: WebAssemblyModule(bytes: bytes).validate())
                guard case .function(let sum) = instance.export("sum") else {
                    throw BenchmarkError.invalidResult("wasm.sum")
                }
                return Trial {
                    try sum.call([.i32(10_000)])
                } check: {
                    $0 == [.i32(50_005_000)]
                }
            },
        ]
    }

    /// Repeat a small (i32) -> i32 function to give validation enough work. Export the first.
    private static func sumModule(functions: Int) -> [UInt8] {
        func size(_ n: Int) -> [UInt8] {
            if n < 128 { return [UInt8(n)] }
            return [UInt8(n & 127) | 128] + size(n >> 7)
        }
        var bytes: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]
        func section(_ id: UInt8, _ payload: [UInt8]) {
            bytes += [id] + size(payload.count) + payload
        }
        section(1, [1, 0x60, 1, 0x7f, 1, 0x7f])
        section(3, size(functions) + Array(repeating: 0, count: functions))
        section(7, [1, 3, 115, 117, 109, 0, 0])
        let body: [UInt8] = [
            1, 1, 0x7f, 0x03, 0x40,  // local sum, loop
            0x20, 1, 0x20, 0, 0x6a, 0x21, 1,  // sum += n
            0x20, 0, 0x41, 1, 0x6b, 0x22, 0, 0x0d, 0,  // repeat while --n
            0x0b, 0x20, 1, 0x0b,  // end loop, return sum
        ]
        var code = size(functions)
        for _ in 0..<functions { code += size(body.count) + body }
        section(10, code)
        return bytes
    }
}
