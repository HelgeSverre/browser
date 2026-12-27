// Measures most of the JavaScript language and its library in one file that runs unchanged on any
// engine shell. Each section returns a checksum, so a run also shows whether engines agree.
//
// Prints one JSON object. Pass section or group names to run only those, and `ms=<n>` for the time
// spent per sample: node language.js calls objects ms=20
// `fill=<n>` instead repeats each section for n milliseconds and prints how often it ran, for a
// caller that measures the process from outside.
//
// A section is a function that does a fixed amount of work and starts from the same state each time.
(function (shellArguments) {
    "use strict";
    var write = typeof console !== "undefined" && console.log ? function (s) { console.log(s); } : print;
    var clock = typeof performance !== "undefined" && performance.now
        ? function () { return performance.now(); }
        : function () { return Date.now(); };
    var given = typeof scriptArgs !== "undefined" ? Array.from(scriptArgs)
        : typeof process !== "undefined" && process.argv ? process.argv.slice(2)
        : Array.from(shellArguments);
    given = given.filter(function (a) { return !/\.js$/.test(a) && a !== "--"; });
    var sampleTime = 25, sampleCount = 5, fill = 0;
    given = given.filter(function (a) {
        if (a.startsWith("ms=")) { sampleTime = Number(a.slice(3)); return false; }
        if (a.startsWith("fill=")) { fill = Number(a.slice(5)); return false; }
        if (a.startsWith("samples=")) { sampleCount = Number(a.slice(8)); return false; }
        return true;
    });

    var sections = [];
    function section(group, name, run) { sections.push({ group: group, name: name, run: run }); }
    /// A section whose syntax or library an engine may lack. `source` is the body of a function that
    /// returns the section, so that a missing feature costs one section and not the whole file.
    function optional(group, name, source) {
        var run = null, reason = "";
        try { run = new Function(source)(); run(); } catch (error) { run = null; reason = String(error); }
        sections.push({ group: group, name: name, run: run, reason: reason });
    }
    function mix(hash, value) { return (Math.imul(hash, 31) + (value | 0)) | 0; }
    function hashText(text) {
        var hash = 7;
        for (var i = 0; i < text.length; i++) hash = mix(hash, text.charCodeAt(i));
        return hash;
    }
    function random(seed) {
        return function () {
            seed = (seed + 0x6d2b79f5) | 0;
            var t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
            t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
            return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
        };
    }

    // MARK: Numbers and operators

    section("numbers", "integer-loop", function () {
        var sum = 0;
        for (var i = 0; i < 20000; i++) sum += i;
        return sum;
    });
    section("numbers", "float-math", function () {
        let x = 0.5, y = 1.5;
        for (let i = 1; i < 5000; i++) {
            x = x * 1.000001 + y / i - 0.25;
            y = Math.sqrt(x * x + y) + Math.abs(x) * 0.125;
            if (y > 100) y -= 100;
        }
        return Math.round(x * 1000) + Math.round(y * 1000);
    });
    section("numbers", "bitwise", function () {
        let a = 0x12345678, b = 0x9abcdef0 | 0;
        for (let i = 0; i < 8000; i++) {
            a = (a << 5) ^ (a >>> 3) ^ b;
            b = (b + (a & 0xffff)) | (i & 7);
            a ^= ~b >> 2;
        }
        return a ^ b;
    });
    section("numbers", "compound-operators", function () {
        let a = 1, b = 2, c = null, d;
        for (let i = 0; i < 4000; i++) {
            a += i; a %= 1009; a *= 3; a -= b; b <<= 1; b &= 1023; b |= 1; b ^= a & 15;
            c ??= i; d ||= a; d &&= d + 1; a **= 1;
            a = +a; b = -(-b); a++; --b;
        }
        return a + b * 7 + c + d;
    });
    section("numbers", "math-library", function () {
        let sum = 0;
        for (let i = 1; i < 1500; i++) {
            sum += Math.floor(i / 3) + Math.ceil(i / 7) + Math.max(i, 700) - Math.min(i, 300, 200);
            sum += Math.trunc(i * 1.7) + Math.sign(500 - i) + Math.hypot(3, 4) + Math.clz32(i);
            sum += Math.round(Math.sin(i) * 8) + Math.round(Math.log2(i)) + Math.imul(i, 77) + Math.fround(i);
        }
        return sum;
    });
    section("numbers", "number-text", function () {
        let hash = 0;
        for (let i = 0; i < 400; i++) {
            hash = mix(hash, String(i * 1.25).length + (i * 7919).toString(16).length);
            hash = mix(hash, parseInt("12" + i, 10) + parseFloat(i + ".5") + Number("0x" + i));
            hash = mix(hash, (i / 7).toFixed(3).length + (i + 0.5).toPrecision(4).length);
        }
        return hash;
    });
    section("numbers", "bigint", function () {
        let a = 1n, b = 1n;
        for (let i = 0; i < 300; i++) { [a, b] = [b, a + b]; if (i % 50 === 0) b = b * 3n + 1n; }
        let c = 1n;
        for (let i = 1n; i < 40n; i++) c *= i;
        return Number(BigInt.asIntN(32, a ^ b)) + Number(c % 1000003n) + (a > b ? 1 : 2) + String(c).length;
    });

    // MARK: Control flow

    section("control", "branches", function () {
        let a = 0, b = 0, c = 0;
        for (let i = 0; i < 8000; i++) {
            if (i % 3 === 0) a++; else if (i % 5 === 0) b += 2; else c += i & 1 ? 1 : 3;
            if (a > b && c > a || i === 77) b++;
        }
        return a + b * 3 + c * 5;
    });
    section("control", "switch-number", function () {
        let sum = 0;
        for (let i = 0; i < 6000; i++) {
            switch (i & 7) {
            case 0: sum += 1; break;
            case 1: sum += 2; break;
            case 2: sum += 3;
            case 3: sum += 4; break;
            case 4: sum -= 1; break;
            case 5: continue;
            default: sum += i & 3;
            }
        }
        return sum;
    });
    section("control", "switch-string", function () {
        const names = ["add", "remove", "update", "move", "none"];
        let sum = 0;
        for (let i = 0; i < 4000; i++) {
            switch (names[i % 5]) {
            case "add": sum += 1; break;
            case "remove": sum += 2; break;
            case "update": sum += 3; break;
            case "move": sum += 4; break;
            default: sum += 5;
            }
        }
        return sum;
    });
    section("control", "labels-and-loops", function () {
        let count = 0, n = 0;
        outer: for (let i = 0; i < 90; i++) {
            for (let j = 0; ; j++) {
                if (j > i) continue outer;
                if (i * j > 6000) break outer;
                count += i ^ j;
            }
        }
        while (n < 2000) n += 3;
        do { n -= 7; } while (n > 0);
        return count + n;
    });
    section("control", "exceptions", function () {
        let sum = 0;
        function risky(i) { if (i % 4 === 0) throw new RangeError("bad " + i); return i; }
        for (let i = 0; i < 400; i++) {
            try { sum += risky(i); } catch (error) {
                sum += error instanceof RangeError ? error.message.length : -1000;
            } finally { sum++; }
        }
        return sum;
    });
    section("control", "try-no-throw", function () {
        let sum = 0;
        for (let i = 0; i < 5000; i++) { try { sum += i & 15; } finally { sum -= 1; } }
        return sum;
    });

    // MARK: Functions

    section("calls", "plain-calls", function () {
        function add(a, b) { return a + b; }
        let sum = 0;
        for (let i = 0; i < 6000; i++) sum = add(sum, i) & 0xffffff;
        return sum;
    });
    section("calls", "recursion", function () {
        function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
        return fib(17);
    });
    section("calls", "closures", function () {
        function counter(step) { let n = 0; return () => (n += step); }
        let sum = 0;
        for (let i = 0; i < 300; i++) { const next = counter(i & 3); for (let j = 0; j < 8; j++) sum += next(); }
        return sum;
    });
    section("calls", "loop-captures", function () {
        const list = [];
        for (let i = 0; i < 800; i++) list.push(() => i);
        let sum = 0;
        for (const f of list) sum += f();
        return sum;
    });
    section("calls", "arguments-rest-spread", function () {
        function old() { let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return s; }
        const rest = (first, ...others) => first + others.length + others[0];
        let sum = 0; const list = [1, 2, 3, 4];
        for (let i = 0; i < 700; i++) sum += old(i, 1, 2) + rest(i, 5, 6) + old(...list, i) + Math.max(...list);
        return sum;
    });
    section("calls", "defaults-destructured", function () {
        function f({ x = 1, y: { z = 2 } = {} } = {}, [a, , b = 3] = [4, 5], k = x + a) { return x + z + a + b + k; }
        let sum = 0;
        for (let i = 0; i < 700; i++) sum += f() + f({ x: i }) + f({ y: { z: i } }, [i, 0, 1]);
        return sum;
    });
    section("calls", "call-apply-bind", function () {
        function f(a, b) { return this.base + a * b; }
        const holder = { base: 3 }, bound = f.bind(holder, 2);
        let sum = 0;
        for (let i = 0; i < 1000; i++) sum += f.call(holder, i, 2) + f.apply(holder, [i, 3]) + bound(i);
        return sum;
    });
    section("calls", "top-level-loop", function () {
        // Code outside of all functions, which is parsed for each run.
        return (0, eval)("var total = 0; for (let i = 0; i < 4000; i++) { if (i % 3) total = (total * 31 + i) | 0; } total;");
    });
    section("calls", "tagged-templates", function () {
        function tag(strings, ...values) { return strings.raw.length + strings[0].length + values[0]; }
        let sum = 0;
        for (let i = 0; i < 1000; i++) sum += tag`item ${i} of ${1000}` + `row ${i}: ${i * 2}`.length;
        return sum;
    });

    // MARK: Objects

    section("objects", "same-shape-reads", function () {
        const points = [];
        for (let i = 0; i < 100; i++) points.push({ x: i, y: i * 2, z: 1 });
        let sum = 0;
        for (let n = 0; n < 20; n++) for (let i = 0; i < 100; i++) { const p = points[i]; sum += p.x + p.y * p.z; }
        return sum;
    });
    section("objects", "mixed-shape-reads", function () {
        const list = [];
        for (let i = 0; i < 64; i++) {
            list.push(i & 1 ? { v: i, a: 1 } : i & 2 ? { a: 1, v: i } : { b: 1, a: 2, v: i });
        }
        let sum = 0;
        for (let n = 0; n < 30; n++) for (let i = 0; i < 64; i++) sum += list[i].v + list[i].a;
        return sum;
    });
    section("objects", "allocate-literals", function () {
        let last = { value: 0, next: null };
        for (let i = 0; i < 1000; i++) last = { value: i, next: i % 10 ? last : null, tag: "n" };
        let sum = 0;
        while (last) { sum += last.value; last = last.next; }
        return sum;
    });
    section("objects", "property-writes", function () {
        const o = { a: 0, b: 0, c: 0 };
        for (let i = 0; i < 3000; i++) { o.a = i; o.b += o.a; o.c = o.b & 1023; o.b -= o.c; }
        return o.a + o.b + o.c;
    });
    section("objects", "computed-keys", function () {
        const counts = {}, keys = ["red", "green", "blue", "alpha", "a longer property name"];
        for (let i = 0; i < 2000; i++) { const k = keys[i % 5]; counts[k] = (counts[k] || 0) + i; }
        return Object.keys(counts).reduce((h, k) => mix(h, counts[k]), 1);
    });
    section("objects", "dictionary-delete", function () {
        const table = {};
        let sum = 0;
        for (let i = 0; i < 600; i++) table["key" + i] = i;
        for (let i = 0; i < 600; i += 2) delete table["key" + i];
        for (const key in table) sum += table[key];
        return sum + ("key1" in table ? 1 : 0) + ("key2" in table ? 10 : 0);
    });
    section("objects", "accessors", function () {
        const o = { n: 1, get twice() { return this.n * 2; }, set twice(v) { this.n = v >> 1; } };
        let sum = 0;
        for (let i = 0; i < 2000; i++) { o.twice = i; sum += o.twice; }
        return sum;
    });
    section("objects", "spread-and-rest", function () {
        let sum = 0;
        for (let i = 0; i < 400; i++) {
            const base = { a: i, b: 2, c: 3 }, next = { ...base, b: i, d: 4 };
            const { a, ...others } = next;
            sum += a + others.b + others.d + Object.keys(others).length;
        }
        return sum;
    });
    section("objects", "object-library", function () {
        let sum = 0;
        for (let i = 0; i < 150; i++) {
            const o = Object.assign({}, { a: i, b: 2 }, { c: 3 });
            for (const [k, v] of Object.entries(o)) sum += k.length + v;
            sum += Object.values(o).length + Object.getOwnPropertyNames(o).length;
            Object.defineProperty(o, "h", { value: 9, enumerable: false });
            const f = Object.freeze(Object.fromEntries([["x", i]]));
            sum += o.h + (Object.isFrozen(f) ? 1 : 0) + (Object.hasOwn(o, "h") ? 1 : 0) + JSON.stringify(o).length;
        }
        return sum;
    });
    section("objects", "optional-chaining", function () {
        const a = { b: { c: { d: 5, f() { return 2; } } } }, none = {};
        let sum = 0;
        for (let i = 0; i < 2000; i++) sum += (a?.b?.c?.d ?? 1) + (none?.b?.c?.d ?? 1) + (a.b.c.f?.() ?? 0) + (none.f?.() ?? 3);
        return sum;
    });
    section("objects", "symbols", function () {
        const id = Symbol("id"); let sum = 0;
        const o = { [id]: 4, get [Symbol.toStringTag]() { return "Box"; }, [Symbol.toPrimitive]() { return 3; } };
        for (let i = 0; i < 800; i++) sum += o[id] + o * 2 + Object.prototype.toString.call(o).length;
        return sum;
    });

    // MARK: Classes

    class Shape {
        static count = 0;
        name = "shape";
        constructor(size) { this.size = size; }
        area() { return 0; }
        describe() { return this.area() + this.name.length; }
        static make(kind, n) { return kind ? new Square(n) : new Circle(n); }
    }
    class Square extends Shape {
        constructor(n) { super(n); this.name = "square"; }
        area() { return this.size * this.size; }
        describe() { return super.describe() + 1; }
    }
    class Circle extends Shape {
        area() { return 3 * this.size * this.size; }
        get diameter() { return this.size * 2; }
    }
    section("classes", "method-calls", function () {
        const list = [];
        for (let i = 0; i < 40; i++) list.push(Shape.make(i & 1, i));
        let sum = 0;
        for (let n = 0; n < 40; n++) for (const shape of list) sum += shape.area();
        return sum;
    });
    section("classes", "construct-derived", function () {
        let sum = 0;
        for (let i = 0; i < 500; i++) sum += new Square(i).size + new Circle(i).diameter;
        return sum;
    });
    section("classes", "fields-and-super", function () {
        class Base { x = 1; y = 2; constructor(n) { this.n = n; } }
        class Point extends Base {
            z = this.x + this.y;
            #w = 4;
            constructor(n) { super(n + 1); this.n += this.z; }
            sum() { return this.n + this.#w; }
        }
        let sum = 0;
        for (let i = 0; i < 400; i++) sum += new Point(i).sum();
        return sum;
    });
    section("classes", "super-methods", function () {
        const s = new Square(3); let sum = 0;
        for (let i = 0; i < 1500; i++) sum += s.describe();
        return sum;
    });
    section("classes", "private-fields", function () {
        class Account {
            #total = 0; static #made = 0;
            constructor() { Account.#made++; }
            #check(n) { return n >= 0; }
            add(n) { if (this.#check(n)) this.#total += n; return this; }
            get total() { return this.#total; }
            static is(o) { return #total in o; }
        }
        const a = new Account(); let hits = 0;
        for (let i = 0; i < 1500; i++) { a.add(i); if (Account.is(a)) hits++; }
        return a.total + hits;
    });
    section("classes", "define-classes", function () {
        let sum = 0;
        for (let i = 0; i < 100; i++) {
            const C = class Local {
                static k = i;
                f = i;
                static { this.k++; }
                go() { return this.f; }
                get v() { return this.f; }
            };
            sum += C.k + new C().v + C.name.length + new C().go();
        }
        return sum;
    });
    section("classes", "prototypes", function () {
        function Animal(n) { this.n = n; }
        Animal.prototype.speak = function () { return this.n; };
        function Dog(n) { Animal.call(this, n); }
        Dog.prototype = Object.create(Animal.prototype, { constructor: { value: Dog } });
        let sum = 0;
        for (let i = 0; i < 800; i++) { const d = new Dog(i); sum += d.speak() + (d instanceof Animal ? 1 : 0); }
        return sum;
    });

    // MARK: Arrays

    section("arrays", "index-read-write", function () {
        const a = new Array(500).fill(0);
        for (let n = 0; n < 6; n++) for (let i = 1; i < a.length; i++) a[i] = (a[i - 1] + i * n) & 0xffff;
        return a[499] + a[250];
    });
    section("arrays", "push-pop-shift", function () {
        const a = []; let sum = 0;
        for (let i = 0; i < 1500; i++) a.push(i);
        for (let i = 0; i < 500; i++) sum += a.pop();
        for (let i = 0; i < 200; i++) { sum += a.shift(); a.unshift(i); a.shift(); }
        return sum + a.length;
    });
    section("arrays", "callbacks", function () {
        const a = Array.from({ length: 300 }, (_, i) => i);
        let sum = a.map(x => x * 2).filter(x => x % 3 === 0).reduce((s, x) => s + x, 0);
        a.forEach(x => { sum += x & 3; });
        return sum + a.findIndex(x => x === 250) + (a.some(x => x > 290) ? 1 : 0) + (a.every(x => x >= 0) ? 1 : 0)
            + a.flatMap(x => [x, 1]).length;
    });
    section("arrays", "sort", function () {
        const next = random(5), a = [];
        for (let i = 0; i < 500; i++) a.push((next() * 10000) | 0);
        const b = a.slice().sort((x, y) => x - y), c = a.map(String).sort();
        return b.reduce(mix, 1) ^ hashText(c.slice(0, 40).join());
    });
    section("arrays", "library", function () {
        let sum = 0;
        for (let i = 0; i < 100; i++) {
            const a = [5, 3, 9, i, [1, [2, 3]]];
            sum += a.flat(2).length + a.indexOf(9) + a.concat([1, 2]).length + a.slice(1, 3)[0] + a.at(-2);
            a.splice(1, 2, 7, 8, 9); a.reverse();
            sum += a.length + (a.includes(8) ? 1 : 0) + [1, 2, 3].join("-").length + a.lastIndexOf(5);
            sum += [3, 1, 2].fill(4, 1).copyWithin(0, 1)[0];
        }
        return sum;
    });
    section("arrays", "destructure-swap", function () {
        let a = 1, b = 2, c = 3, sum = 0;
        for (let i = 0; i < 1500; i++) { [a, b, c] = [b, c, a + 1]; const [x, , ...r] = [a, b, c, i]; sum += x + r.length; }
        return sum + a + b + c;
    });
    section("arrays", "typed-arrays", function () {
        const f = new Float64Array(400), u = new Uint8Array(400), v = new DataView(new ArrayBuffer(64));
        for (let i = 0; i < 400; i++) { f[i] = i * 0.5; u[i] = i * 3; }
        let sum = 0;
        for (let i = 0; i < 400; i++) sum += f[i] * 2 + u[i];
        for (let i = 0; i < 300; i++) { v.setUint32((i & 7) * 4, i * 7919, true); sum += v.getUint16((i & 7) * 4, true); }
        return sum + u.subarray(3, 9).length + Array.from(u.slice(0, 5)).length + new Set(u).size;
    });

    // MARK: Strings and regular expressions

    section("strings", "concatenate", function () {
        let s = "";
        for (let i = 0; i < 1500; i++) s += i & 1 ? "ab" : "c";
        return hashText(s);
    });
    section("strings", "char-codes", function () {
        const s = "The quick brown fox jumps over the lazy dog. ".repeat(20);
        let sum = 0;
        for (let i = 0; i < s.length; i++) sum = mix(sum, s.charCodeAt(i) + (s[i] === " " ? 1 : 0));
        return sum;
    });
    section("strings", "unicode", function () {
        const s = "h\u00e9llo \u65e5\u672c \ud83d\ude00 na\u00efve ".repeat(12);
        let sum = 0;
        for (const ch of s) sum = mix(sum, ch.codePointAt(0));
        return sum + [...s].length + s.normalize("NFD").length + s.indexOf("na\u00efve") + s.toUpperCase().length;
    });
    section("strings", "library", function () {
        let sum = 0;
        for (let i = 0; i < 150; i++) {
            const s = "  Item-" + i + ",alpha,beta  ";
            const parts = s.trim().split(",");
            sum += parts.length + s.indexOf("beta") + s.slice(3, 8).length + parts[0].toLowerCase().length;
            sum += "5".padStart(4, "0").length + s.replace("alpha", "x").length + (s.includes("beta") ? 1 : 0);
            sum += (parts[1].startsWith("al") ? 1 : 0) + (parts[2].endsWith("ta") ? 1 : 0) + s.lastIndexOf(",");
            sum += "a-b-c".replaceAll("-", "").length + s.substring(2, 6).localeCompare("Item");
        }
        return sum;
    });
    section("strings", "regexp", function () {
        const text = "2024-01-15 error=42 user=bob@example.com path=/a/b; 2023-12-31 error=7 user=al@test.org path=/c; ".repeat(3);
        let sum = 0;
        for (const m of text.matchAll(/(?<year>\d{4})-(?<month>\d\d)-(\d\d)/g)) sum += Number(m.groups.year) + Number(m[3]);
        sum += (text.match(/[\w.]+@[\w.]+/g) || []).join("").length;
        sum += text.replace(/error=(\d+)/g, (_, n) => "e" + n * 2).length + text.split(/;\s*/).length;
        sum += /^(?:a|b)*?c$/.test("ababababc") ? 1 : 0;
        const sticky = /\s*(\w+|.)/y; let n = 0;
        while (sticky.lastIndex < 150 && sticky.exec(text)) n++;
        return sum + n;
    });
    section("strings", "json", function () {
        const data = { list: [], name: "test \"quoted\" \n text", nested: { a: [1, 2.5, null, true], b: {} } };
        for (let i = 0; i < 60; i++) data.list.push({ id: i, label: "item " + i, on: i % 2 === 0 });
        const text = JSON.stringify(data), back = JSON.parse(text);
        return hashText(text) + back.list.length + JSON.stringify(back, null, 2).length
            + JSON.parse(text, (k, v) => typeof v === "number" ? v + 1 : v).list[3].id;
    });
    section("strings", "uri-and-date", function () {
        let sum = 0;
        for (let i = 0; i < 100; i++) {
            const u = encodeURIComponent("a b&c=\u00e9/" + i);
            sum += u.length + decodeURIComponent(u).length + encodeURI("x y" + i).length;
            const d = new Date(Date.UTC(2024, i % 12, 1 + (i % 28), i % 24));
            d.setUTCDate(d.getUTCDate() + 40);
            sum += d.toISOString().length + d.getUTCMonth() + d.getUTCDay() + Date.parse("2024-02-29T00:00:00Z") / 86400000;
        }
        return sum;
    });

    // MARK: Collections and iteration

    section("collections", "map-and-set", function () {
        const map = new Map(), set = new Set(); let sum = 0;
        for (let i = 0; i < 700; i++) { map.set(i % 97, (map.get(i % 97) || 0) + i); map.set("k" + (i % 13), i); set.add(i * 7 % 101); }
        for (const [k, v] of map) sum += typeof k === "number" ? k + v : v;
        for (const v of set) sum += v;
        map.forEach((v, k) => { if (map.has(k)) sum++; });
        map.delete(3); return sum + map.size + set.size;
    });
    section("collections", "object-keys", function () {
        const keys = [], weak = new WeakMap(), marks = new WeakSet(), map = new Map(); let sum = 0;
        for (let i = 0; i < 300; i++) { const k = { i }; keys.push(k); weak.set(k, i); map.set(k, i * 2); if (i & 1) marks.add(k); }
        for (const k of keys) sum += weak.get(k) + map.get(k) + (marks.has(k) ? 1 : 0);
        return sum;
    });
    section("collections", "for-of-in", function () {
        const a = Array.from({ length: 400 }, (_, i) => i), o = { a: 1, b: 2, c: 3, d: 4 }; let sum = 0;
        for (let n = 0; n < 5; n++) for (const x of a) sum += x;
        for (const [i, x] of a.entries()) sum += i * x & 3;
        for (let n = 0; n < 100; n++) for (const k in o) sum += o[k];
        return sum;
    });
    section("collections", "custom-iterators", function () {
        const range = n => ({ [Symbol.iterator]() { let i = 0; return { next: () => i < n ? { value: i++, done: false } : { value: undefined, done: true }, return() { return {}; } }; } });
        let sum = 0;
        for (const x of range(600)) sum += x;
        for (const x of range(600)) { if (x > 300) break; sum += x; }
        return sum + Math.max(...range(50)) + Array.from(range(50)).length;
    });
    section("collections", "generators", function () {
        function* range(n) { for (let i = 0; i < n; i++) yield i; }
        function* both(n) { yield* range(n); const got = yield -1; yield got; }
        let sum = 0;
        for (const x of range(600)) sum += x;
        const g = both(200); for (let i = 0; i < 201; i++) sum += g.next().value;
        return sum + g.next(7).value + (g.return(5).done ? 1 : 0);
    });
    section("collections", "generator-pipeline", function () {
        function* source(n) { let a = 1; while (n--) { a = a * 48271 % 2147483647; yield a; } }
        function* map(it, f) { for (const x of it) yield f(x); }
        function* filter(it, f) { try { for (const x of it) if (f(x)) yield x; } finally { closed++; } }
        let sum = 0, closed = 0;
        for (const x of filter(map(source(250), x => x % 1000), x => x & 1)) sum += x;
        return sum + closed;
    });
    section("collections", "yield-star-chain", function () {
        // Each value of a deep node passes through one delegation for each level above it.
        function* walk(low, high) {
            if (low > high) return 0;
            const middle = (low + high) >> 1;
            const below = yield* walk(low, middle - 1);
            yield middle;
            return below + 1 + (yield* walk(middle + 1, high));
        }
        let sum = 0;
        const g = walk(1, 127);
        let step = g.next();
        for (; !step.done; step = g.next()) sum += step.value;
        return sum + step.value;
    });

    // MARK: Asynchronous code

    section("async", "await-loop", async function () {
        async function step(i) { return i * 2; }
        let sum = 0;
        for (let i = 0; i < 400; i++) sum += await step(i);
        return sum;
    });
    section("async", "await-values", async function () {
        let sum = 0;
        for (let i = 0; i < 600; i++) sum += await i;
        return sum;
    });
    section("async", "async-sync-body", async function () {
        // Most of an async function on a page runs between its awaits.
        let sum = 0;
        for (let i = 0; i < 4000; i++) { sum = (sum * 31 + i) | 0; if (i % 1000 === 0) await null; }
        return sum;
    });
    section("async", "async-no-await", async function () {
        async function clamp(v, max) { if (v < 0) return 0; return v > max ? max : v; }
        let last;
        for (let i = 0; i < 1000; i++) last = clamp(i, 700);
        return last;
    });
    section("async", "promise-chains", function () {
        let p = Promise.resolve(0);
        for (let i = 0; i < 300; i++) p = p.then(x => x + i);
        return Promise.all([p, Promise.race([1, 2]), Promise.allSettled([Promise.reject(1), 2])
            .then(r => r.length), Promise.any([Promise.reject(0), 9])]).then(v => v[0] + v[1] + v[2] + v[3]);
    });
    section("async", "async-errors", async function () {
        async function fail(i) { if (i & 1) throw new Error("x" + i); return i; }
        let sum = 0;
        for (let i = 0; i < 200; i++) { try { sum += await fail(i); } catch (e) { sum += e.message.length; } finally { sum++; } }
        return sum;
    });
    section("async", "async-generators", async function () {
        async function* ticks(n) { for (let i = 0; i < n; i++) { await null; yield i; } }
        let sum = 0;
        for await (const x of ticks(150)) sum += x;
        for await (const x of [Promise.resolve(3), 4]) sum += x;
        return sum;
    });

    // MARK: Metaprogramming

    section("meta", "proxy-and-reflect", function () {
        const log = { n: 0 }, target = { a: 1, b: 2 };
        const p = new Proxy(target, {
            get(t, k, r) { log.n++; return Reflect.get(t, k, r); },
            set(t, k, v) { t[k] = v & 255; return true; },
            has(t, k) { return k === "magic" || k in t; },
            ownKeys(t) { return Reflect.ownKeys(t); },
        });
        let sum = 0;
        for (let i = 0; i < 500; i++) { p.a = i; sum += p.a + p.b + ("magic" in p ? 1 : 0); }
        return sum + log.n + Object.keys(p).length + Reflect.construct(Square, [4]).area() + Reflect.ownKeys(target).length;
    });
    section("meta", "indirect-eval-and-function", function () {
        const evaluate = eval; let sum = 0;
        for (let i = 0; i < 30; i++) {
            sum += new Function("a", "b", "return a * b + " + i)(i, 2) + evaluate("(function(){ var x = " + i + "; return x * x; })()");
        }
        return sum;
    });
    section("meta", "getters-on-prototype", function () {
        const base = { get kind() { return this.k * 2; } };
        const list = [1, 2, 3, 4].map(k => Object.setPrototypeOf({ k }, base)); let sum = 0;
        for (let i = 0; i < 1500; i++) sum += list[i & 3].kind;
        return sum;
    });

    // MARK: Programs

    section("programs", "tokenizer-parser-interpreter", function () {
        const source = "let a = 3; let b = a * (4 + 2) - 7 / 7; while (a < 60) { a = a + 1; b = b + a * 2; if (b > 900) { b = b - 900; } } b + a;";
        function tokenize(text) {
            const out = []; let i = 0;
            while (i < text.length) {
                const c = text[i];
                if (c === " ") { i++; continue; }
                if (c >= "0" && c <= "9") { let j = i; while (text[j] >= "0" && text[j] <= "9") j++; out.push({ type: "num", value: +text.slice(i, j) }); i = j; continue; }
                if (c >= "a" && c <= "z") { let j = i; while (text[j] >= "a" && text[j] <= "z") j++; out.push({ type: "id", value: text.slice(i, j) }); i = j; continue; }
                out.push({ type: "op", value: c }); i++;
            }
            out.push({ type: "end", value: "" }); return out;
        }
        class Parser {
            constructor(tokens) { this.tokens = tokens; this.i = 0; }
            get peek() { return this.tokens[this.i]; }
            next() { return this.tokens[this.i++]; }
            eat(v) { if (this.peek.value === v) { this.i++; return true; } return false; }
            program() { const body = []; while (this.peek.type !== "end") body.push(this.statement()); return { kind: "block", body }; }
            block() { const body = []; this.eat("{"); while (!this.eat("}")) body.push(this.statement()); return { kind: "block", body }; }
            statement() {
                if (this.eat("while")) return { kind: "while", test: this.paren(), body: this.block() };
                if (this.eat("if")) return { kind: "if", test: this.paren(), body: this.block() };
                const declares = this.eat("let");
                const start = this.i, token = this.next();
                if (token.type === "id" && this.eat("=")) { const value = this.compare(); this.eat(";"); return { kind: "set", name: token.value, value, declares }; }
                this.i = start; const value = this.compare(); this.eat(";"); return { kind: "expr", value };
            }
            paren() { this.eat("("); const e = this.compare(); this.eat(")"); return e; }
            binary(ops, next) { let left = next.call(this); while (ops.includes(this.peek.value) && this.peek.type === "op") { const op = this.next().value; left = { kind: "bin", op, left, right: next.call(this) }; } return left; }
            compare() { return this.binary("<>", this.sum); }
            sum() { return this.binary("+-", this.product); }
            product() { return this.binary("*/", this.atom); }
            atom() { const t = this.peek; if (t.value === "(") return this.paren(); this.next(); return t.type === "num" ? { kind: "num", value: t.value } : { kind: "var", name: t.value }; }
        }
        function run(node, env) {
            switch (node.kind) {
            case "block": { let last; for (const s of node.body) last = run(s, env); return last; }
            case "while": while (run(node.test, env)) run(node.body, env); return;
            case "if": if (run(node.test, env)) run(node.body, env); return;
            case "set": env.set(node.name, run(node.value, env)); return;
            case "expr": return run(node.value, env);
            case "num": return node.value;
            case "var": return env.get(node.name);
            case "bin": {
                const l = run(node.left, env), r = run(node.right, env);
                switch (node.op) { case "+": return l + r; case "-": return l - r; case "*": return l * r; case "/": return l / r; case "<": return l < r; default: return l > r; }
            }
            }
        }
        return run(new Parser(tokenize(source)).program(), new Map());
    });
    section("programs", "nbody", function () {
        const bodies = [[0, 0, 0, 0, 0, 0, 39.47], [4.84, -1.16, -0.1, 0.6, 2.81, -0.02, 0.037], [8.34, 4.12, -0.4, -1.01, 1.82, 0.008, 0.011], [12.89, -15.11, -0.22, 1.08, 0.86, -0.01, 0.0017]]
            .map(([x, y, z, vx, vy, vz, mass]) => ({ x, y, z, vx, vy, vz, mass }));
        for (let step = 0; step < 60; step++) {
            for (let i = 0; i < bodies.length; i++) {
                const a = bodies[i];
                for (let j = i + 1; j < bodies.length; j++) {
                    const b = bodies[j], dx = a.x - b.x, dy = a.y - b.y, dz = a.z - b.z;
                    const d2 = dx * dx + dy * dy + dz * dz, mag = 0.01 / (d2 * Math.sqrt(d2));
                    a.vx -= dx * b.mass * mag; a.vy -= dy * b.mass * mag; a.vz -= dz * b.mass * mag;
                    b.vx += dx * a.mass * mag; b.vy += dy * a.mass * mag; b.vz += dz * a.mass * mag;
                }
            }
            for (const b of bodies) { b.x += 0.01 * b.vx; b.y += 0.01 * b.vy; b.z += 0.01 * b.vz; }
        }
        return bodies.reduce((s, b) => s + Math.round(b.x * 1000) + Math.round(b.vy * 1000), 0);
    });
    section("programs", "sha256", function () {
        const K = [], H = []; let n = 2;
        while (K.length < 64) {
            let prime = true;
            for (let f = 2; f * f <= n; f++) if (n % f === 0) { prime = false; break; }
            if (prime) { if (H.length < 8) H.push((Math.sqrt(n) % 1) * 4294967296 | 0); K.push((Math.cbrt(n) % 1) * 4294967296 | 0); }
            n++;
        }
        const bytes = Array.from("hello hello hello", c => c.charCodeAt(0)), bits = bytes.length * 8, w = new Int32Array(64);
        bytes.push(128); while (bytes.length % 64 !== 56) bytes.push(0);
        bytes.push(0, 0, 0, 0, bits >>> 24, bits >>> 16 & 255, bits >>> 8 & 255, bits & 255);
        const rot = (x, r) => x >>> r | x << 32 - r;
        for (let round = 0; round < 4; round++) for (let at = 0; at < bytes.length; at += 64) {
            for (let i = 0; i < 16; i++) w[i] = bytes[at + i * 4] << 24 | bytes[at + i * 4 + 1] << 16 | bytes[at + i * 4 + 2] << 8 | bytes[at + i * 4 + 3];
            for (let i = 16; i < 64; i++) { const x = w[i - 15], y = w[i - 2]; w[i] = w[i - 16] + (rot(x, 7) ^ rot(x, 18) ^ x >>> 3) + w[i - 7] + (rot(y, 17) ^ rot(y, 19) ^ y >>> 10) | 0; }
            let [a, b, c, d, e, f, g, h] = H;
            for (let i = 0; i < 64; i++) {
                const t1 = h + (rot(e, 6) ^ rot(e, 11) ^ rot(e, 25)) + (e & f ^ ~e & g) + K[i] + w[i] | 0;
                const t2 = (rot(a, 2) ^ rot(a, 13) ^ rot(a, 22)) + (a & b ^ a & c ^ b & c) | 0;
                h = g; g = f; f = e; e = d + t1 | 0; d = c; c = b; b = a; a = t1 + t2 | 0;
            }
            [a, b, c, d, e, f, g, h].forEach((v, i) => { H[i] = H[i] + v | 0; });
        }
        return H.reduce(mix, 0);
    });
    section("programs", "virtual-dom-diff", function () {
        const h = (tag, props, ...children) => ({ tag, props: props || {}, children: children.flat() });
        const view = (items, active) => h("ul", { class: "list" }, items.map(i => h("li", { key: i, class: i === active ? "on" : "off" }, h("span", null, "Item " + i), i % 2 ? h("b", { title: "t" + i }) : "even")));
        const patches = [];
        function diff(a, b, path) {
            if (typeof a === "string" || typeof b === "string") { if (a !== b) patches.push({ path, type: "text", b }); return; }
            if (a.tag !== b.tag) { patches.push({ path, type: "replace" }); return; }
            for (const k of new Set([...Object.keys(a.props), ...Object.keys(b.props)])) if (a.props[k] !== b.props[k]) patches.push({ path, type: "prop", k });
            for (let i = 0; i < Math.max(a.children.length, b.children.length); i++) {
                if (!a.children[i] || !b.children[i]) patches.push({ path: [...path, i], type: a.children[i] ? "remove" : "add" });
                else diff(a.children[i], b.children[i], [...path, i]);
            }
        }
        const items = Array.from({ length: 30 }, (_, i) => i);
        diff(view(items, 3), view([...items.slice(5), 100, 101], 9), []);
        return patches.length + patches.reduce((s, p) => s + p.path.length + p.type.length, 0);
    });
    section("programs", "priority-queue-paths", function () {
        class Heap {
            items = [];
            push(cost, node) { const a = this.items; let i = a.length; a.push({ cost, node }); while (i > 0) { const p = (i - 1) >> 1; if (a[p].cost <= a[i].cost) break; [a[p], a[i]] = [a[i], a[p]]; i = p; } }
            pop() { const a = this.items, top = a[0], last = a.pop(); if (a.length) { a[0] = last; let i = 0; for (;;) { let m = i; const l = 2 * i + 1, r = l + 1; if (l < a.length && a[l].cost < a[m].cost) m = l; if (r < a.length && a[r].cost < a[m].cost) m = r; if (m === i) break; [a[m], a[i]] = [a[i], a[m]]; i = m; } } return top; }
        }
        const size = 14, next = random(11), grid = Array.from({ length: size * size }, () => 1 + (next() * 9 | 0));
        const best = new Array(size * size).fill(Infinity), heap = new Heap(); best[0] = 0; heap.push(0, 0);
        while (heap.items.length) {
            const { cost, node } = heap.pop(); if (cost > best[node]) continue;
            const x = node % size, y = node / size | 0;
            for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) {
                const nx = x + dx, ny = y + dy; if (nx < 0 || ny < 0 || nx >= size || ny >= size) continue;
                const to = ny * size + nx, c = cost + grid[to]; if (c < best[to]) { best[to] = c; heap.push(c, to); }
            }
        }
        return best[size * size - 1] * 1000 + best.reduce((a, b) => a + b, 0);
    });
    section("programs", "event-store", function () {
        class Emitter { #on = new Map(); on(t, f) { (this.#on.get(t) ?? this.#on.set(t, []).get(t)).push(f); return () => this.#on.set(t, this.#on.get(t).filter(g => g !== f)); } emit(t, ...a) { for (const f of this.#on.get(t) ?? []) f(...a); } }
        class Store extends Emitter { constructor(reduce, state) { super(); this.reduce = reduce; this.state = state; } dispatch(action) { this.state = this.reduce(this.state, action); this.emit("change", this.state, action); } }
        const store = new Store((s, { type, n = 1 }) => { switch (type) { case "add": return { ...s, total: s.total + n, log: [...s.log.slice(-4), n] }; case "reset": return { ...s, total: 0 }; default: return s; } }, { total: 0, log: [] });
        let seen = 0; const stop = store.on("change", ({ total }) => { seen += total; });
        for (let i = 0; i < 300; i++) store.dispatch(i % 50 === 49 ? { type: "reset" } : { type: "add", n: i });
        stop(); store.dispatch({ type: "add" });
        return seen + store.state.total + store.state.log.length;
    });

    // MARK: Newer features

    optional("newer", "iterator-helpers", "return function () { let s = 0; for (let i = 0; i < 20; i++) s += [1,2,3,4,5,6].values().map(x => x * 2).filter(x => x > 4).drop(1).take(2).reduce((a, b) => a + b, 0); return s; };");
    optional("newer", "set-methods-and-grouping", "return function () { let s = 0; for (let i = 0; i < 40; i++) { const a = new Set([1,2,3,i]), b = new Set([2,3,4]); s += a.union(b).size + a.intersection(b).size + a.difference(b).size + (a.isSubsetOf(b) ? 1 : 0); s += Object.groupBy([1,2,3,4], x => x & 1 ? 'odd' : 'even').odd.length + Map.groupBy([1,2,3], x => x & 1).size; } return s; };");
    optional("newer", "array-copies", "return function () { let s = 0; for (let i = 0; i < 100; i++) { const a = [3,1,2,i]; s += a.toSorted((x, y) => x - y)[0] + a.toReversed()[0] + a.with(1, 9)[1] + a.toSpliced(0, 1).length + a.findLast(x => x > 1); } return s; };");
    optional("newer", "regexp-unicode-sets", "return function () { let s = 0; const r = /[\\p{L}--[a-m]]+/gv, t = 'hello world \\u00e9t\\u00e9 '.repeat(5); for (const m of t.matchAll(r)) s += m[0].length + m.index; return s + (/(?<=\\$)\\d+/.exec('cost $45')[0] | 0); };");
    optional("newer", "using-declarations", "return function () { let s = 0; for (let i = 0; i < 100; i++) { using a = { [Symbol.dispose]() { s += i; } }; s++; } return s; };");
    optional("newer", "structured-errors", "return function () { let s = 0; for (let i = 0; i < 100; i++) { try { throw new AggregateError([new Error('a')], 'm', { cause: i }); } catch ({ errors, cause }) { s += errors.length + cause; } } return s + Promise.withResolvers.name.length; };");
    // Direct eval gives its function a scope that no engine can resolve ahead of time.
    optional("dynamic", "direct-eval", "return function () { let s = 0; for (let i = 0; i < 40; i++) { s += eval('i + ' + i); } return s; };");
    optional("dynamic", "with-statement", "return function () { var s = 0, o = { a: 1, b: 2 }; for (var i = 0; i < 300; i++) with (o) { a = a + 1; s += a + b; } return s; };");

    // MARK: Running

    async function measure(item) {
        if (!item.run) return { unsupported: item.reason };
        async function batch(count) {
            const start = clock(); let value;
            for (let i = 0; i < count; i++) { value = item.run(); if (value instanceof Promise) value = await value; }
            return { time: clock() - start, value };
        }
        if (fill) {
            let runs = 0, size = 1, value;
            for (const start = clock(); runs === 0 || clock() - start < fill; size *= 2) {
                value = (await batch(size)).value;
                runs += size;
            }
            return { runs, sum: String(value) };
        }
        const first = await batch(1);
        let count = 1, last = first;
        // The warm-up also finds how many runs fill one sample.
        while (last.time < sampleTime * 0.6 && count < 1e7) {
            count = last.time < 1 ? count * 8 : Math.max(count + 1, Math.ceil(count * sampleTime / last.time));
            last = await batch(count);
        }
        const samples = [];
        for (let i = 0; i < sampleCount; i++) samples.push((last = await batch(count)).time / count * 1000);
        samples.sort((a, b) => a - b);
        return {
            us: samples[samples.length >> 1], best: samples[0],
            sum: String(last.value), stable: String(first.value) === String(last.value),
        };
    }
    async function main() {
        const results = {};
        for (const item of sections) {
            const name = item.group + "/" + item.name;
            if (given.length && !given.includes(item.group) && !given.includes(item.name) && !given.includes(name)) continue;
            try { results[name] = await measure(item); } catch (error) { results[name] = { failed: String(error) }; }
        }
        write(JSON.stringify(results));
    }
    main().then(null, function (error) { write("benchmark failed: " + error); });
})(typeof arguments === "undefined" ? [] : arguments);
