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
        // Each iteration adds three properties to a new object, then reads a method
        // from its prototype.
        ScriptWorkload(
            name: "js.construct-fields",
            source: """
                (function () {
                    "use strict";
                    class Point {
                        constructor(x, y, z) {
                            this.x = x;
                            this.y = y;
                            this.z = z;
                        }
                        total() { return this.x + this.y + this.z; }
                    }
                    let sum = 0;
                    for (let i = 0; i < 2000; i++) {
                        const point = new Point(i, 1, 2);
                        sum += point.total();
                    }
                    return sum;
                })
                """,
            expected: 2_005_000
        ),
        bytecodeMachine("js.bytecode-switch", dispatch: "switch"),
        bytecodeMachine("js.bytecode-table", dispatch: "table"),
        // A closure reads and writes variables of the two functions around it.
        ScriptWorkload(
            name: "js.captured-variables",
            source: """
                (function () {
                    var a = 1, b = 2, sum = 0;
                    function outer() {
                        var c = 3;
                        function inner() { sum = sum + a + b + c; c = c + 1; }
                        for (var i = 0; i < 100; i++) inner();
                        return c;
                    }
                    return function () {
                        sum = 0;
                        var last = 0;
                        for (var n = 0; n < 40; n++) last = outer();
                        return sum + last;
                    };
                })()
                """,
            expected: 40 * (100 * 3 + (3 + 102) * 100 / 2) + 103
        ),
        stringIndex,
        // Eight objects of two shapes share one read site for each property and method.
        ScriptWorkload(
            name: "js.property-lookup",
            source: """
                (function () {
                    function Shape(kind, w, h) { this.kind = kind; this.w = w; this.h = h; }
                    Shape.prototype.area = function () { return this.w * this.h; };
                    var shapes = [];
                    for (var i = 0; i < 8; i++) {
                        var shape = new Shape(i, i + 1, 2);
                        if (i & 1) shape.label = "odd";
                        shapes.push(shape);
                    }
                    return function () {
                        var sum = 0;
                        for (var n = 0; n < 250; n++) {
                            for (var i = 0; i < shapes.length; i++) {
                                var s = shapes[i];
                                sum += s.w + s.h + s.kind + s.area();
                            }
                        }
                        return sum;
                    };
                })()
                """,
            expected: 250 * (36 + 16 + 28 + 72)
        ),
        // One site reads and writes a thousand objects that have the same properties.
        ScriptWorkload(
            name: "js.many-objects",
            source: """
                (function () {
                    var items = [];
                    for (var i = 0; i < 1000; i++) items.push({ id: i, size: 2, total: 0 });
                    return function () {
                        var sum = 0;
                        for (var n = 1; n <= 4; n++) {
                            for (var i = 0; i < items.length; i++) {
                                var item = items[i];
                                item.total = item.id * n + item.size;
                                sum += item.total;
                            }
                        }
                        return sum;
                    };
                })()
                """,
            expected: 10 * (999 * 1000 / 2) + 4 * 2 * 1000
        ),
        // Every record has the same keys.
        ScriptWorkload(
            name: "js.parse-records",
            source: """
                (function () {
                    var records = [];
                    for (var i = 0; i < 2000; i++) {
                        records.push({ id: i, name: "item " + i, size: { width: i, height: 2 }, tags: ["a"] });
                    }
                    var text = JSON.stringify(records);
                    return function () {
                        var records = JSON.parse(text), sum = 0;
                        for (var i = 0; i < records.length; i++) sum += records[i].id + records[i].size.height;
                        return sum;
                    };
                })()
                """,
            expected: 1999 * 2000 / 2 + 2 * 2000
        ),
        // Forty objects are used as maps. No two of them have a key in common.
        ScriptWorkload(
            name: "js.parse-maps",
            source: """
                (function () {
                    var maps = [];
                    for (var i = 0; i < 40; i++) {
                        var map = {};
                        for (var j = 0; j < 200; j++) map["key-" + i + "-" + j] = j;
                        maps.push(map);
                    }
                    var text = JSON.stringify(maps);
                    return function () {
                        var maps = JSON.parse(text), sum = 0;
                        for (var i = 0; i < maps.length; i++) sum += maps[i]["key-" + i + "-199"];
                        return sum;
                    };
                })()
                """,
            expected: 40 * 199
        ),
        // One function called through `Reflect.apply`, `call`, `apply` and a bound function.
        ScriptWorkload(
            name: "js.indirect-calls",
            source: """
                (function () {
                    function add(a, b) { return this.base + a + b; }
                    var holder = { base: 1 };
                    var bound = add.bind(holder, 2);
                    return function () {
                        var sum = 0;
                        for (var i = 0; i < 1000; i++) {
                            sum += Reflect.apply(add, holder, [i, 1]);
                            sum += add.call(holder, i, 2);
                            sum += add.apply(holder, [i, 3]);
                            sum += bound(i);
                        }
                        return sum;
                    };
                })()
                """,
            expected: 4 * (999 * 1000 / 2) + 12 * 1000
        ),
        // Each node is in a cycle with itself and holds an array. One in fifty outlives the run.
        ScriptWorkload(
            name: "js.object-churn",
            source: """
                (function () {
                    var keep = [];
                    for (var i = 0; i < 2000; i++) {
                        var node = { id: i, items: [i, i + 1], next: null };
                        node.self = node;
                        if (i % 50 === 0) keep.push(node);
                    }
                    return keep.length;
                })
                """,
            expected: 40
        ),
        // Neither the arrays nor the functions outlive their round.
        ScriptWorkload(
            name: "js.array-literals",
            source: """
                (function () {
                    var sum = 0;
                    for (var i = 0; i < 2000; i++) {
                        var pair = [i, i + 1];
                        sum += pair[1];
                    }
                    return sum;
                })
                """,
            expected: 2_000 * 2_001 / 2
        ),
        ScriptWorkload(
            name: "js.closures",
            source: """
                (function () {
                    "use strict";
                    var offset = 3;
                    var sum = 0;
                    for (var i = 0; i < 2000; i++) {
                        var shift = x => x + offset;
                        sum += shift(i);
                    }
                    return sum;
                })
                """,
            expected: 1_999 * 2_000 / 2 + 3 * 2_000
        ),
    ]

    /// Reads every UTF-16 code unit of a string that holds characters outside ASCII.
    private static var stringIndex: ScriptWorkload {
        let piece = "a\u{e9}\u{65e5}\u{672c}x-"
        let text = (0..<256).map { piece + String($0) }.joined()
        return ScriptWorkload(
            name: "js.string-index",
            source: """
                (function () {
                    var text = "";
                    for (var i = 0; i < 256; i++) text += "\(piece)" + i;
                    return function () {
                        var sum = 0;
                        for (var i = 0; i < text.length; i++) sum = (sum + text.charCodeAt(i)) & 65535;
                        return sum;
                    };
                })()
                """,
            expected: text.utf16.reduce(0) { ($0 + Int($1)) & 65535 }
        )
    }

    /// A small register machine decodes masked bytes, then reaches its registers through
    /// helper closures. Each run executes 1,204 instructions, through a `switch` or a table
    /// of closures, inside a `try` statement.
    private static func bytecodeMachine(_ name: String, dispatch: String) -> ScriptWorkload {
        ScriptWorkload(
            name: name,
            source: """
                (function (useTable) {
                    var LOADK = 1, ADD = 2, XOR = 3, JNZ = 4, CALL = 5, PUSH = 6, DEC = 7, HALT = 8;
                    var program = [LOADK, 0, 200, LOADK, 1, 0, LOADK, 2, 7,
                        ADD, 1, 0, XOR, 1, 2, PUSH, 1, 0, CALL, 1, 0, DEC, 0, 0, JNZ, 0, 9, HALT, 0, 0];
                    var key = 90, code = program.map(function (b) { return b ^ key; });
                    var natives = [function (a, b) { return (a + b) & 65535; }];
                    return function () {
                        var regs = [0, 0, 0, 0], stack = [], pc = 0, running = true;
                        function next() { return code[pc++] ^ key; }
                        function get(i) { return regs[i]; }
                        function set(i, v) { regs[i] = v; }
                        function add() { var r = next(), s = next(); set(r, (get(r) + get(s)) & 65535); }
                        function call() {
                            var r = next(), f = next();
                            set(r, Reflect.apply(natives[f], undefined, [get(r), stack.pop()]));
                        }
                        var table = {};
                        table[LOADK] = function () { var r = next(); set(r, next()); };
                        table[ADD] = add;
                        table[XOR] = function () { var r = next(), s = next(); set(r, get(r) ^ get(s)); };
                        table[JNZ] = function () { var r = next(), t = next(); if (get(r) !== 0) pc = t; };
                        table[CALL] = call;
                        table[PUSH] = function () { var r = next(); next(); stack.push(get(r)); };
                        table[DEC] = function () { var r = next(); next(); set(r, get(r) - 1); };
                        table[HALT] = function () { running = false; };
                        for (; running;) {
                            try {
                                var op = next();
                                if (useTable) { table[op](); continue; }
                                switch (op) {
                                case LOADK: var r = next(); set(r, next()); break;
                                case ADD: add(); break;
                                case XOR: var c = next(), d = next(); set(c, get(c) ^ get(d)); break;
                                case JNZ: var e = next(), t = next(); if (get(e) !== 0) pc = t; break;
                                case CALL: call(); break;
                                case PUSH: var h = next(); next(); stack.push(get(h)); break;
                                case DEC: var k = next(); next(); set(k, get(k) - 1); break;
                                case HALT: running = false; break;
                                }
                            } catch (error) { running = false; throw error; }
                        }
                        return regs[1];
                    };
                })(\(dispatch == "table"))
                """,
            expected: 27_496
        )
    }

    static func make() -> [Benchmark] {
        let scripts = shared.map { benchmark($0) }
        // Pages record source positions for every call.
        let traced = benchmark(bytecodeMachine("js.bytecode-traced", dispatch: "switch"), traced: true)
        return parsing() + scripts + [traced, hostGetter(), collectCycles()] + wasm()
    }

    private static func benchmark(_ workload: ScriptWorkload, traced: Bool = false) -> Benchmark {
        Benchmark(workload.name) {
            let realm = Realm()
            if traced { realm.context.enableSourceTracking() }
            let callback = try realm.context.callback(from: realm.context.evaluate(workload.source))
            return Trial {
                try realm.context.invoke(callback)
            } check: { result in
                guard case .number(let number) = result else { return false }
                return number == Double(workload.expected)
            }
        }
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

    /// Reads a getter of the embedding application that eight objects inherit through two prototypes.
    private static func hostGetter() -> Benchmark {
        final class Size {
            let width: Double
            init(width: Double) { self.width = width }
        }
        return Benchmark("js.host-getter", units: 4_000, unit: "reads") {
            let realm = Realm()
            let base = realm.context.installHostInterface("Box") { interface in
                interface.getter("width") { receiver in
                    guard case .object(let object) = receiver, let size = object.hostState as? Size else {
                        return .undefined
                    }
                    return .number(size.width)
                }
            }
            let prototype = realm.context.installHostInterface("SmallBox", inheriting: base)
            let boxes = (0..<8).map { width in
                let box = realm.context.makeHostObject(prototype: prototype)
                box.hostState = Size(width: Double(width))
                return JSValue.object(box)
            }
            let source = """
                (function (...boxes) {
                    var sum = 0;
                    for (var i = 0; i < 4000; i++) sum += boxes[i & 7].width;
                    return sum;
                })
                """
            let callback = try realm.context.callback(from: realm.context.evaluate(source))
            return Trial {
                try realm.context.invoke(callback, arguments: boxes)
            } check: { result in
                guard case .number(let sum) = result else { return false }
                return sum == 500 * 28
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
        let bytes = sumModule(functions: functions, local: 0x7f, step: [0x20, 0, 0x6a])  // sum += n
        // f32x4.add [1, 2, 3, 4]. The second workload first rotates the four
        // lanes with i8x16.shuffle, so every four iterations add 10 to each lane.
        let add: [UInt8] = [
            0xfd, 12, 0, 0, 128, 63, 0, 0, 0, 64, 0, 0, 64, 64, 0, 0, 128, 64,
            0xfd, 0xe4, 1,
        ]
        let rotate: [UInt8] = [
            0x20, 1, 0xfd, 13, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
        ]
        let firstLane: [UInt8] = [0xfd, 27, 0]  // i32x4.extract_lane, returning the exact float bits
        func run(_ name: String, _ module: [UInt8], count: Int32, expected: Int32) -> Benchmark {
            Benchmark(name) {
                let instance = try WebAssemblyInstance(module: WebAssemblyModule(bytes: module).validate())
                guard case .function(let sum) = instance.export("sum") else {
                    throw BenchmarkError.invalidResult(name)
                }
                return Trial {
                    try sum.call([.i32(count)])
                } check: {
                    $0 == [.i32(expected)]
                }
            }
        }
        return [
            Benchmark("wasm.validate", units: bytes.count, unit: "bytes") {
                Trial {
                    try WebAssemblyModule(bytes: bytes).validate()
                } check: {
                    $0.functions.count == functions
                }
            },
            run("wasm.sum", bytes, count: 10_000, expected: 50_005_000),
            run(
                "wasm.simd.add",
                sumModule(local: 0x7b, step: add, extract: firstLane),
                count: 10_001,
                expected: Int32(bitPattern: Float(10_001).bitPattern)
            ),
            run(
                "wasm.simd.rotate-add",
                sumModule(local: 0x7b, step: rotate + add, extract: firstLane),
                count: 10_001,
                expected: Int32(bitPattern: Float(25_001).bitPattern)
            ),
        ]
    }

    /// Repeat a small (i32) -> i32 function to give validation enough work. Export the first.
    private static func sumModule(
        functions: Int = 1,
        local: UInt8,
        step: [UInt8],
        extract: [UInt8] = []
    ) -> [UInt8] {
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
        var body: [UInt8] = [1, 1, local, 0x03, 0x40, 0x20, 1]  // local sum, loop, get sum
        body += step
        body += [
            0x21, 1,  // set sum
            0x20, 0, 0x41, 1, 0x6b, 0x22, 0, 0x0d, 0,  // repeat while --n
            0x0b, 0x20, 1,  // end loop, get sum
        ]
        body += extract
        body.append(0x0b)
        var code = size(functions)
        for _ in 0..<functions { code += size(body.count) + body }
        section(10, code)
        return bytes
    }
}
