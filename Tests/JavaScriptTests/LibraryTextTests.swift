import Testing

@testable import JavaScript

@Suite("String, JSON, BigInt and Date functions")
struct LibraryTextTests {
    /// Evaluates scripts that return true, each in a realm of its own.
    private func check(_ scripts: [String]) throws {
        for script in scripts {
            #expect(try JSContext().evaluate("'use strict';" + script).description == "true", "\(script)")
        }
    }

    @Test("a string that others were made from by adding to it keeps its own text")
    func sharedStorage() throws {
        try check([
            """
            let text = "a string of more than sixteen characters";
            for (let i = 0; i < 4; i++) text += "-";
            const first = text + "first", second = text + "second", wide = text + "\\u65e5";
            text.endsWith("----") && first.endsWith("-first") && second.endsWith("-second")
                && wide.length === text.length + 1 && wide.at(-1) === "\\u65e5"
            """,
            """
            const part = "0123456789abcdef";
            const text = `${part}${part}`, more = `${text}${1}${text}`;
            text === part + part && more === text + "1" + text
            """,
            """
            let base = "x".repeat(20);
            const first = base + "ab", second = base + "cde", short = `${base}${7}${"yz"}`;
            base += "q";
            first === "x".repeat(20) + "ab" && second === "x".repeat(20) + "cde"
                && short === "x".repeat(20) + "7yz" && base === "x".repeat(20) + "q"
            """,
        ])
    }

    @Test("functions treat every UTF-16 code unit the same, with and without a surrogate partner")
    func surrogates() throws {
        try check([
            "'x\\ud83d\\ude00'.indexOf('\\ude00') === 2 && 'x\\ud83d\\ude00'.split('').length === 3",
            "[...'\\ude00\\ud83d\\ude00\\ud83d'].map(c => c.length).join() === '1,2,1'",
            "'\\ud83d'.concat('\\ude00') === '\\u{1f600}' && ('\\ud83d' + '\\ude00').codePointAt(0) === 0x1f600",
            """
            const long = '\\u{1f600}' + 'a'.repeat(14) + '\\ud83d';
            'a\\ud83d'.codePointAt(1) === 0xd83d && '\\ud83d\\ude00'.codePointAt(1) === 0xde00
                && 'ab'.codePointAt(2) === undefined && 'ab'.codePointAt(-1) === undefined
                && long.codePointAt(0) === 0x1f600 && long.codePointAt(long.length - 1) === 0xd83d
            """,
            "'\\ud800\\u00e9'.toUpperCase() === '\\ud800\\u00c9' && '\\ud800e\\u0301'.normalize() === '\\ud800\\u00e9'",
            "'\\uffff' > '\\u{10000}' && 'b' > 'abc' && !('a' > 'ab') && '' < '\\0'",
        ])
    }

    @Test("case conversion uses the full mappings and the context of a final sigma")
    func caseConversion() throws {
        try check([
            "'stra\\u00dfe \\ufb01'.toUpperCase() === 'STRASSE FI' && '\\u0130'.toLowerCase() === 'i\\u0307'",
            "'\\u039f\\u03a3 \\u03a3 \\u039f\\u03a3.\\u0391'.toLowerCase() === '\\u03bf\\u03c2 \\u03c3 \\u03bf\\u03c3.\\u03b1'",
            "'THE QUICK BROWN FOX @[`{'.toLowerCase() === 'the quick brown fox @[`{'",
            """
            "a-b-c".replaceAll("-", "") === "abc" && "---".replaceAll("-", "") === ""
                && "abc".replaceAll("-", "x") === "abc" && "a-b-c".replaceAll("-", ":") === "a:b:c"
                && "ab".replaceAll("", "-") === "-a-b-"
                && "a-b-c-d-e-f-g-h".replaceAll("-", "X") === "aXbXcXdXeXfXgXh"
                && "5".padStart(4, "0") === "0005" && "5".padEnd(4, "0") === "5000"
                && "5".padStart(6, "ab") === "ababa5" && "5".padEnd(6, "ab") === "5ababa"
                && "".padStart(4, "x") === "xxxx" && "x".padStart(1, "0") === "x"
                && "ab,cd,ef".split(",").join("|") === "ab|cd|ef"
                && ",a,,b,".split(",").join("|") === "|a||b|"
                && "a,b,c".split(",", 2).join("|") === "a|b"
                && "a,b,c".split(",", 0).length === 0
                && "01234567890123456".lastIndexOf("0") === 10
                && "01234567890123456".lastIndexOf("z") === -1
                && "abcdefghij".indexOf("def") === 3 && "abcdefghij".indexOf("j") === 9
                && "abcdefghij".indexOf("z") === -1 && "a$b".replaceAll("$", "x") === "axb"
                && "a-b".replaceAll("-", "$$") === "a$b"
            """,
        ])
    }

    @Test("a loop over a string observes the iterator of strings and closes it")
    func stringIteration() throws {
        try check([
            """
            const seen = [];
            for (const c of "ab\\u{1f600}c") { if (c === "c") break; seen.push(c); }
            seen.join() === "a,b,\\u{1f600}"
            """,
            """
            const prototype = Object.getPrototypeOf(""[Symbol.iterator]()), next = prototype.next;
            let count = 0;
            for (const c of "abc") {
                if (!count++) prototype.next = function () { return { done: true } };
            }
            const changed = [..."abc"].length;
            prototype.next = next;
            count === 3 && changed === 0
            """,
            """
            const own = String.prototype[Symbol.iterator];
            String.prototype[Symbol.iterator] = function* () { yield this.length; };
            const [length] = "abcd", all = [..."xy"];
            String.prototype[Symbol.iterator] = own;
            length === 4 && all.join() === "2"
            """,
        ])
    }

    @Test("collation orders ASCII texts like the library does", arguments: ["en", "nb", "cs", "sv", "th"])
    func collation(locale: String) throws {
        // Comparisons of a new collator go to the library.
        #expect(
            try JSContext().evaluate(
                """
                const parts = ["", "a", "A", "aa", "Aa", "ab", "ch", "c", "h", "z", "-", " ", "_", "1", "10", "9", "\\0"];
                const texts = parts.flatMap(a => parts.map(b => a + b));
                const options = [undefined, { sensitivity: "base" }, { caseFirst: "upper" }, { numeric: true },
                    { sensitivity: "case" }, { ignorePunctuation: true }];
                options.every(option => {
                    const kept = new Intl.Collator("\(locale)", option);
                    for (let i = 0; i < 1000; i++) kept.compare("a", "b");
                    return texts.every((text, i) => {
                        const other = texts[(i * 7 + 3) % texts.length];
                        return kept.compare(text, other) === text.localeCompare(other, "\(locale)", option);
                    });
                })
                """
            ).description == "true"
        )
    }

    @Test("JSON text becomes properties in order, whatever the last object had")
    func parsing() throws {
        try check([
            #"""
            const log = [];
            JSON.parse(' {"z":1,"2":-0,"z":1.00,"next":{"n":5},"s":"\\u0061"} ', function(k, v, ctx) {
                if (k === "2") this.next = { n: 5 };
                log.push([k, ctx.source, arguments.length]);
                return v;
            });
            JSON.stringify(log) === '[["2","-0",3],["z","1.00",3],["n",null,3],["next",null,3],["s","\\"\\\\u0061\\"",3],["",null,3]]'
            """#,
            """
            const sources = [];
            JSON.parse('[{"v": 3e2}, {"v": 30.0}, 0, true]', function(k, v, ctx) {
                if (k === '0') { this[2] = -0; this[3] = true; }
                if (typeof v !== 'object') sources.push(ctx.source);
                return v;
            });
            sources.join('|') === '3e2|30.0||true'
            """,
            """
            const list = JSON.parse('[{"a":1,"b":2},{"a":3,"b":4,"c":5},{"a":6},{"b":7,"a":8},{"a":1,"b":2,"a":9},{}]');
            list.map(o => Object.entries(o).join(";")).join("|") === "a,1;b,2|a,3;b,4;c,5|a,6|b,7;a,8|a,9;b,2|"
            """,
            """
            const value = JSON.parse('{"b":1,"2":2,"a":3,"1":4,"__proto__":5}');
            Object.keys(value).join() === "1,2,b,a,__proto__" && Object.getPrototypeOf(value) === Object.prototype
            """,
            "JSON.parse('[-0, 1.5e3, 0.1, 123456789012345678901, 1e-7, 5e-324, 1e999]').map(String).join() "
                + "=== '0,1500,0.1,123456789012345680000,1e-7,5e-324,Infinity' && Object.is(JSON.parse('-0'), -0)",
            "JSON.parse('\"\\\\ud83d\\\\ude00\\\\n\\\\/\\u65e5\"') === '\\u{1f600}\\n/\\u65e5'",
            """
            ['01', '1.', '+1', '-', '[1,]', '{"a":1,}', '"\\t"', '"\\\\x"', '[1 2]', '{"a" 1}', 'tru', '', '1 1']
                .every(text => { try { JSON.parse(text); return false; } catch (e) { return e instanceof SyntaxError; } })
            """,
            """
            const names = [];
            const value = JSON.parse('{"a":[1,2,3],"b":{"c":4}}', function (name, value) {
                names.push(name);
                if (name === "0") this.length = 2;
                return name === "c" ? undefined : typeof value === "number" ? value * 2 : value;
            });
            names.join() === "0,1,2,a,c,b," && JSON.stringify(value) === '{"a":[2,4],"b":{}}'
            """,
            """
            const text = '{"n":1.00,"s":"a"}';
            const twoArg = JSON.parse(text, (k, v) => typeof v === 'number' ? v + 1 : v);
            const twoArgHolder = JSON.parse('1.5', function (k, v) { return k === '' ? this[k] : v; });
            const threeArg = JSON.parse(text, (k, v, ctx) => k === 'n' ? ctx.source : v);
            const destructured = JSON.parse(text, (k, v, { source }) => k === 'n' ? source : v);
            const defaultThird = JSON.parse(text, (k, v, ctx = {}) => k === 'n' ? ctx.source : v);
            const defaultUsesArgs = JSON.parse(text, function (k, v = arguments[2].source) {
                return k === 'n' ? arguments[2].source : v;
            });
            const viaArguments = JSON.parse(text, function (k, v) {
                return k === 'n' ? arguments[2].source : v;
            });
            const viaRest = JSON.parse(text, (...args) => args[0] === 'n' ? args[2].source : args[1]);
            const viaEval = JSON.parse(text, function (k, v) {
                return k === 'n' ? eval('arguments[2].source') : v;
            });
            const viaNestedEval = JSON.parse(text, function (k, v) {
                return k === 'n' ? (() => eval('arguments[2].source'))() : v;
            });
            const bound = JSON.parse(text, (function (prefix, k, v, ctx) {
                return k === 'n' ? prefix + ctx.source : v;
            }).bind(null, 'src:'));
            const proxy = JSON.parse(text, new Proxy((k, v) => v, {
                apply(target, thisArg, args) { return args[0] === 'n' ? args[2].source : args[1]; }
            }));
            const outerArgs = (function () {
                return JSON.parse(text, (k, v) => k === 'n' ? arguments[2] : v);
            })(0, 1, 'outer');
            const shadowedArgs = JSON.parse(text, new Function('k', 'v',
                "let arguments = 7; return k === 'n' ? arguments : v;"
            ));
            const withScope = JSON.parse(text, new Function('k', 'v',
                "with ({}) { return k === 'n' ? arguments[2].source : v; }"
            ));
            const seenKeys = [];
            const mutated = JSON.parse('{"a":1,"b":2,"c":3}', function (k, v) {
                seenKeys.push(k + ':' + v);
                if (k === 'a') {
                    delete this.b;
                    Object.defineProperty(this, 'c', { get() { return 9; }, configurable: true });
                    this.d = 4;
                }
                return v;
            });
            twoArg.n === 2 && twoArg.s === 'a' && twoArgHolder === 1.5
                && threeArg.n === '1.00' && destructured.n === '1.00'
                && defaultThird.n === '1.00' && defaultUsesArgs.n === '1.00'
                && viaArguments.n === '1.00' && viaRest.n === '1.00'
                && viaEval.n === '1.00' && viaNestedEval.n === '1.00'
                && bound.n === 'src:1.00' && proxy.n === '1.00'
                && outerArgs.n === 'outer' && shadowedArgs.n === 7
                && withScope.n === '1.00'
                && seenKeys.join('|') === 'a:1|b:undefined|c:9|:[object Object]'
                && !('b' in mutated) && mutated.c === 9 && mutated.d === 4
            """,
        ])
        let depth = 100_000
        let nested = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        let context = JSContext()
        context.setGlobal("nested", value: .string(nested))
        #expect(
            try context.evaluate(
                "let value = JSON.parse(nested), depth = 0; while (value) { value = value[0]; depth++; } depth"
            ).description == "\(depth)"
        )
    }

    @Test("JSON.stringify observes changes that conversions make to the objects it is writing")
    func writing() throws {
        try check([
            """
            const raw = JSON.rawJSON("9007199254740993");
            JSON.isRawJSON(raw) && !JSON.isRawJSON({rawJSON: "0"}) && !JSON.isRawJSON(new Proxy(raw, {})) &&
                Object.getPrototypeOf(raw) === null && Object.isFrozen(raw) && Object.keys(raw).join() === "rawJSON" &&
                JSON.stringify([raw, { toJSON() { return JSON.rawJSON('1.0e2'); } }]) === '[9007199254740993,1.0e2]' &&
                JSON.stringify(raw, () => 4) === '4' && JSON.stringify(4, () => raw) === raw.rawJSON
            """,
            """
            [' 1', 'true\\n', '{}', '[1]', 'nullx', '1.', ''].every(text => {
                try { JSON.rawJSON(text); return false; } catch (e) { return e instanceof SyntaxError; }
            })
            """,
            """
            const value = { a: { toJSON() { delete value.b; value.c = 5; value.e = 6; return 1; } }, b: 2, c: 3, d: 4 };
            JSON.stringify(value) === '{"a":1,"c":5,"d":4}'
            """,
            """
            const list = [{ toJSON() { list.length = 2; return 0; } }, 2, 3];
            JSON.stringify(list) === "[0,2,null]"
            """,
            """
            const value = { b: 1, 2: "x", get a() { return [undefined, () => 1, , NaN, -0]; }, u: undefined };
            JSON.stringify(value, null, 1) ===
                '{\\n "2": "x",\\n "b": 1,\\n "a": [\\n  null,\\n  null,\\n  null,\\n  null,\\n  0\\n ]\\n}'
            """,
            "JSON.stringify('\\ud83d\\ude00 \\ud83d \\\\ \" \\u0001\\u007f') === '\"\\ud83d\\ude00 \\\\ud83d \\\\\\\\ \\\\\" \\\\u0001\\u007f\"'",
            """
            const seen = [];
            const text = JSON.stringify({ a: [1, { b: 2 }] }, function (name, value) {
                seen.push(name + (Array.isArray(this) ? "!" : ""));
                return typeof value === "number" ? value + 1 : value;
            });
            text === '{"a":[2,{"b":3}]}' && seen.join() === ",a,0!,1!,b"
            """,
            """
            const value = {}; value.list = [value];
            try { JSON.stringify(value); false } catch (e) { e instanceof TypeError }
            """,
            """
            JSON.stringify("a") === '"a"' && "AAAAAAAAAAAAAAAAA".toLowerCase() === "aaaaaaaaaaaaaaaaa"
                && (() => { try { JSON.stringify(Object(1n)); return false; } catch (e) { return e instanceof TypeError; } })()
            """,
        ])
    }

    @Test("BigInt operations agree with the definitions of division, two's complement and text")
    func bigIntegers() throws {
        try check([
            """
            const values = [0n, 1n, 10n, 2n ** 32n, 2n ** 63n, 2n ** 64n, 2n ** 127n, 2n ** 128n, 3n ** 100n, 2n ** 192n,
                (2n ** 64n - 1n) << 128n, 7n ** 200n].flatMap(v => [v, v - 1n, v + 1n, -v, 1n - v]);
            values.every(a => values.every(b =>
                (b === 0n || (a / b) * b + a % b === a && (a % b < 0n ? -(a % b) : a % b) < (b < 0n ? -b : b))
                && (a + b) - b === a && a * b === b * a && (a + b) * (a - b) === a * a - b * b
                && (a & b) + (a | b) === a + b && (a ^ b) === (a | b) - (a & b) && ~a === -a - 1n
                && (a < b) === (a - b < 0n) && (a === b) === (a - b === 0n)))
            """,
            """
            const values = [5n, -5n, 2n ** 127n, -(2n ** 127n), 3n ** 150n, -(3n ** 150n)];
            values.every(v => [0n, 1n, 63n, 64n, 65n, 200n].every(n =>
                v << n === v * 2n ** n && (v << n) >> n === v && v >> n === (v - ((v % 2n ** n) + 2n ** n) % 2n ** n) / 2n ** n
                && BigInt.asUintN(Number(n), v) === ((v % 2n ** n) + 2n ** n) % 2n ** n
                && (BigInt.asIntN(Number(n), v) - v) % 2n ** n === 0n))
            """,
            """
            const value = -(3n ** 150n);
            BigInt(value.toString()) === value && BigInt("0x" + (-value).toString(16)) === -value
                && (2n ** 128n).toString() === "340282366920938463463374607431768211456"
                && (10n ** 40n).toString() === "1" + "0".repeat(40) && (35n ** 30n).toString(35) === "1" + "0".repeat(30)
            """,
            """
            const maxWord = (1n << 64n) - 1n;
            const carry = (maxWord << 128n) | (maxWord << 64n) | maxWord;
            (carry + 1n === (1n << 192n)) && ((1n << 192n) - 1n === carry)
                && (-(carry) - 1n === -(1n << 192n)) && (-(1n << 192n) + 1n === -carry)
                && (carry * 3n === (1n << 192n) * 3n - 3n) && (3n * carry === carry * 3n)
                && (carry * -1n === -carry) && (carry * 0n === 0n)
                && ((1n << 112n) - 1n === (1n << 112n) + (-1n))
                && ((-(1n << 112n)) + 1n === -((1n << 112n) - 1n))
                && ((carry + 0n) === carry) && ((0n - carry) === -carry)
                && ((carry + 7n) % 1000003n === ((carry % 1000003n) + 7n) % 1000003n)
                && ((carry ^ (1n << 190n)) === carry - (1n << 190n))
                && ((1n << 130n) - ((1n << 130n) - 5n) === 5n)
                && (5n - (1n << 130n) === -((1n << 130n) - 5n))
            """,
            """
            Number(2n ** 53n + 1n) === 2 ** 53 && Number(2n ** 200n + 2n ** 147n) === 2 ** 200
                && Number(2n ** 200n + 2n ** 147n + 1n) === 2 ** 200 + 2 ** 148 && Number(-(2n ** 1024n)) === -Infinity
                && Number(2n ** 1024n - 2n ** 970n) === Infinity && Number(2n ** 1024n - 2n ** 970n - 1n) === Number.MAX_VALUE
            """,
            """
            const max4 = (1n << 256n) - 1n;
            const five = 1n << 256n;
            const negMinSmall = -(1n << 111n);
            const justOverSmall = 1n << 111n;
            const a4 = (0x123456789abcdef0n << 192n) | (0xfedcba9876543210n << 128n) | (1n << 64n) | 7n;
            const b4 = (0x0000000000000001n << 192n) | (0x0123456789abcdefn << 128n) | (2n << 64n) | 9n;
            (max4 + 1n === five) && (five - 1n === max4) && (five - max4 === 1n)
                && (-max4 - 1n === -five) && (-five + 1n === -max4) && (negMinSmall - 1n === -(justOverSmall + 1n))
                && (a4 * 2n === a4 << 1n) && (max4 * 3n === (five * 3n) - 3n) && (3n * max4 === max4 * 3n)
                && (max4 * -1n === -max4) && ((-max4) * (-2n) === max4 << 1n) && (max4 > a4) && (a4 < max4)
                && (-max4 < -a4) && (-a4 > -max4) && (a4 === ((a4 + b4) - b4))
                && ((a4 ^ b4) === ((a4 | b4) - (a4 & b4))) && ((max4 ^ max4) === 0n)
                && ((five - five) === 0n) && ((five ^ (five | 5n)) === 5n)
                && (((a4 << 64n) >> 64n) === a4) && (BigInt.asIntN(32, a4 ^ b4) === 14n)
                && ((negMinSmall + negMinSmall) === -(1n << 112n))
                && ((justOverSmall + justOverSmall) === (1n << 112n))
                && ((max4 + 1n) - 1n === max4) && ((1n << 255n) + (1n << 255n) === five)
            """,
            """
            const pos111 = 1n << 111n;
            const neg111 = -(1n << 111n);
            const limbs3 = (1n << 153n) + (0x123456789abcdef0n << 64n) + 77n;
            const limbs4 = (0x8000000000000001n << 192n) | (0xffffffffffffffffn << 128n) | 12345n;
            const limbs5 = (1n << 256n) + limbs4;
            const mod32 = 1000003n;
            (pos111 * -1n === neg111) && (-1n * pos111 === neg111) && (pos111 * 1n === pos111)
                && (limbs3 % mod32 === limbs3 - (limbs3 / mod32) * mod32)
                && ((-limbs3) % mod32 === -(limbs3 % mod32))
                && (limbs3 % (-mod32) === limbs3 % mod32)
                && ((-limbs3) % (-mod32) === -(limbs3 % mod32))
                && (limbs4 % 97n === limbs4 - (limbs4 / 97n) * 97n)
                && ((-limbs4) % 97n === -(limbs4 % 97n))
                && (limbs4 % 0xffffffffn === limbs4 - (limbs4 / 0xffffffffn) * 0xffffffffn)
                && (limbs5 % mod32 === limbs5 - (limbs5 / mod32) * mod32)
                && (limbs3 % limbs3 === 0n) && (limbs4 % (1n << 255n) === limbs4 - (1n << 255n))
                && (BigInt(limbs3.toString()) === limbs3) && (BigInt((-limbs3).toString()) === -limbs3)
                && (BigInt(limbs4.toString()) === limbs4) && (BigInt((-limbs4).toString()) === -limbs4)
                && (BigInt(limbs5.toString()) === limbs5) && (BigInt((-limbs5).toString()) === -limbs5)
                && ((-(1n << 63n)) % -1n === 0n) && ((-(1n << 63n)) % 1n === 0n)
                && ((10n ** 19n - 1n).toString() === "9".repeat(19))
                && ((10n ** 19n).toString() === "1" + "0".repeat(19))
                && ((10n ** 38n - 1n).toString() === "9".repeat(38))
                && ((10n ** 38n).toString() === "1" + "0".repeat(38))
                && ((10n ** 57n).toString() === "1" + "0".repeat(57))
                && ((10n ** 77n).toString() === "1" + "0".repeat(77))
                && (BigInt.asIntN(32, limbs4 ^ limbs3) === BigInt.asIntN(32, (limbs4 & ~limbs3) | (~limbs4 & limbs3)))
                && ((limbs4 + limbs4) === limbs4 * 2n) && ((limbs4 - (-limbs4)) === limbs4 * 2n)
                && ((-limbs4 - limbs4) === -(limbs4 * 2n)) && ((limbs4 * 0n) === 0n) && ((0n * limbs4) === 0n)
                && ((limbs4 + 0n) === limbs4) && ((limbs4 - 0n) === limbs4)
            """,
        ])
    }

    @Test("dates are calculated in the proleptic Gregorian calendar up to the limits of time values")
    func dates() throws {
        try check([
            """
            Date.UTC(275760, 8, 13) === 8.64e15 && isNaN(Date.UTC(275760, 8, 13, 0, 0, 0, 1))
                && new Date(-8.64e15).toISOString() === "-271821-04-20T00:00:00.000Z"
                && new Date(Date.UTC(1900, 1, 29)).getUTCMonth() === 2 && new Date(Date.UTC(2000, 1, 29)).getUTCDate() === 29
            """,
            """
            let time = -62167219200000, matches = true;
            for (let day = 0; day < 800; day++, time += 86400000 * 1009) {
                const date = new Date(time);
                matches &&= Date.parse(date.toISOString()) === time
                    && Date.parse(date.toUTCString()) === time && date.getUTCDay() === ((time / 86400000 + 4) % 7 + 7) % 7;
            }
            matches
            """,
            """
            const order = [], number = (name, value) => ({ valueOf() { order.push(name); return value; } });
            const date = new Date(NaN);
            isNaN(date.setUTCHours(number("h", 1), number("m", 2))) && order.join() === "h,m" && isNaN(date.getTime())
                && new Date(0).setUTCMonth(14, 0) === Date.UTC(1971, 1, 28)
            """,
            """
            Date.parse("2024-02-29") === Date.UTC(2024, 1, 29) && isNaN(Date.parse("2023-02-29"))
                && Date.parse("2024-02-29T24:00Z") === Date.UTC(2024, 2, 1) && isNaN(Date.parse("2024-02-29T24:01Z"))
                && Date.parse("+002024-02-29T12:30:15.1239+01:30") === Date.UTC(2024, 1, 29, 11, 0, 15, 123)
                && Date.parse("Thu, 29 Feb 2024 12:00:00 GMT") === Date.UTC(2024, 1, 29, 12)
                && isNaN(Date.parse("Jan 1 300000000")) && isNaN(Date.parse("Jan 1 -300000000"))
                && isNaN(Date.parse("Jan 1 2024 GMT+9999"))
            """,
        ])
    }

    @Test("URI functions reject what is not well-formed and keep what they must")
    func uris() throws {
        try check([
            """
            const text = "a b&c=\\u00e9/\\u65e5\\u{1f600}%\\u007f";
            encodeURIComponent(text) === "a%20b%26c%3D%C3%A9%2F%E6%97%A5%F0%9F%98%80%25%7F"
                && decodeURIComponent(encodeURIComponent(text)) === text && decodeURI("%2F%41%23") === "%2FA%23"
                && unescape(escape(text)) === text && unescape("%u12%4") === "%u12%4"
            """,
            """
            ["%", "%4", "%C0%80", "%ED%A0%80", "%F5%80%80%80", "%E6%97", "%80", "%zz"]
                .every(text => { try { decodeURIComponent(text); return false; } catch (e) { return e instanceof URIError; } })
            """,
        ])
    }
}
