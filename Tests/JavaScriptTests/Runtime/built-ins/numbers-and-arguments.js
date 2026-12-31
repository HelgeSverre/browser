describe("coercion and numeric formatting", () => {
    test("localized numbers share grouping, decimal digits and signs across entry points", () => {
        expect((1234567.89).toLocaleString("en-IN")).toBe("12,34,567.89");
        expect(new Number(1234.5).toLocaleString("de-DE")).toBe("1.234,5");
        const formatter = Intl.NumberFormat(["zz-ZZ", "en-US"], { minimumFractionDigits: 2 });
        const format = formatter.format;
        expect(format).toBe(formatter.format);
        expect(formatter.resolvedOptions().locale).toBe("en-US");
        expect(format(-0)).toBe("-0.00");
        expect(format(12345)).toBe("12,345.00");
        expect(format("9007199254740993.25")).toBe("9,007,199,254,740,993.25");
        expect((1234).toLocaleString("en-US", { useGrouping: "min2" })).toBe("1234");
        expect((123).toLocaleString("en-US-u-nu-arab")).toBe("١٢٣");
        expect(formatter.formatToParts(-1234.5).map(p => p.type).join(","))
            .toBe("minusSign,integer,group,integer,decimal,fraction");
        expect((9007199254740993n).toLocaleString("en-US")).toBe("9,007,199,254,740,993");
    });

    test("localized precision rounds decimal ties and preserves the sign of rounded zero", () => {
        const money = new Intl.NumberFormat("en-US", { style: "currency", currency: "usd" });
        expect(money.format(1.005)).toBe("$1.01");
        expect(money.format(-0.001)).toBe("-$0.00");
        expect((0.375).toLocaleString("en-US", { style: "percent" })).toBe("38%");
        expect((1234.5).toLocaleString("en-US", { maximumSignificantDigits: 2, useGrouping: false })).toBe("1200");
        expect((-0).toLocaleString("en-US", { signDisplay: "exceptZero" })).toBe("0");
        expect((2.5).toLocaleString("en-US", { maximumFractionDigits: 0, roundingMode: "halfEven" })).toBe("2");
        const quarters = { minimumFractionDigits: 2, maximumFractionDigits: 2, roundingIncrement: 25 };
        expect((9.875).toLocaleString("en-US", quarters)).toBe("10.00");
        expect((Infinity).toLocaleString("en-US")).toBe("∞");
        const compact = new Intl.NumberFormat("en-US", {
            notation: "compact",
            maximumFractionDigits: 1,
            roundingMode: "trunc",
        });
        expect(compact.resolvedOptions().notation).toBe("compact");
        expect(compact.resolvedOptions().compactDisplay).toBe("short");
        expect(compact.format(12999)).toBe("12.9K");
        expect(compact.format(1500000)).toBe("1.5M");
        expect(compact.formatToParts(12999).map(p => p.type).join(","))
            .toBe("integer,decimal,fraction,compact");
        const defaultCompact = new Intl.NumberFormat("en-US", { notation: "compact" });
        expect(defaultCompact.format(1234)).toBe("1.2K");
        expect(defaultCompact.format(999950)).toBe("1M");
        expect((12345).toLocaleString("en-US", { notation: "scientific", maximumFractionDigits: 2 }))
            .toBe("1.23E4");
        expect((12345).toLocaleString("en-US", { notation: "engineering", maximumFractionDigits: 2 }))
            .toBe("12.35E3");
    });

    test("number format validation precedes formatting and rejects incompatible receivers", () => {
        expect(() => Intl.NumberFormat(["en-US", "en_US"])).toThrow(RangeError);
        expect(() => Intl.NumberFormat("en", { style: "currency" })).toThrow(TypeError);
        expect(() => (0).toLocaleString("en", { minimumIntegerDigits: 0 })).toThrow(RangeError);
        expect(() => Intl.NumberFormat("en", { minimumFractionDigits: 3, maximumFractionDigits: 2 })).toThrow(RangeError);
        expect(() => Intl.NumberFormat("en", { maximumFractionDigits: 101 })).toThrow(RangeError);
        expect(() => Intl.NumberFormat("en", { roundingIncrement: 25, maximumSignificantDigits: 1 })).toThrow(TypeError);
        expect(() => Intl.NumberFormat.prototype.resolvedOptions.call({})).toThrow(TypeError);
        expect(() => Number.prototype.toLocaleString.call("1", "en_US")).toThrow(TypeError);
    });

    test("primitive conversion, parsing, and equality follow ECMAScript rules", () => {
        const primitive = { valueOf() { return 2; } };
        expect(primitive * 3).toBe(6);
        expect([1, [2, 3]] + "").toBe("1,2,3");
        expect("b" > "a").toBe(true);
        expect(0.1 + 0.2).toBe(0.30000000000000004);
        expect(+"0x10").toBe(16);
        expect(+" 12 ").toBe(12);
        expect(+"1e3").toBe(1000);
        expect(+"").toBe(0);
        expect(+"1_0").toBe(NaN);
        expect(+"Infinity").toBe(Infinity);
        expect(parseInt("ff", 16)).toBe(255);
        expect(parseFloat("3.5px")).toBe(3.5);
        expect(null == undefined).toBe(true);
        expect(null !== undefined).toBe(true);
        expect(NaN !== NaN).toBe(true);
        expect("1" == 1).toBe(true);
    });

    test("BigInt conversions preserve integer precision and reject implicit narrowing", () => {
        const value = BigInt("  +18446744073709551617 ");
        expect(typeof value).toBe("bigint");
        expect(value).toBe(0x1_00000000_00000001n);
        expect(value.toString(16)).toBe("10000000000000001");
        expect(BigInt("0b111") + BigInt("0o10")).toBe(15n);
        expect(BigInt(2 ** 100)).toBe(1n << 100n);
        expect(BigInt(true)).toBe(1n);
        expect(Object(value).valueOf()).toBe(value);
        expect(({ 18446744073709551617n: 1 })[value]).toBe(1);
        expect(value == "18446744073709551617").toBe(true);
        expect(value > Number(value)).toBe(true);
        expect(value == Number(value)).toBe(false);
        expect(1n < "1.5").toBe(false);
        expect(1n < 1.5).toBe(true);
        expect(() => new BigInt(1)).toThrow(TypeError);
        expect(() => BigInt(1.5)).toThrow(RangeError);
        expect(() => BigInt("-0x1")).toThrow(SyntaxError);
        for (const invalid of ["01n", "1.0n", "2e1n", "0b1_n", "1na"])
            expect(() => eval(invalid)).toThrow(SyntaxError);
        expect(() => BigInt.asUintN(8, 1)).toThrow(TypeError);
        expect(() => +value).toThrow(TypeError);
        expect(() => value + 1).toThrow(TypeError);
    });

    test("BigInt arithmetic carries, divides toward zero and sign-extends", () => {
        let n = 2n ** 64n - 1n;
        expect(n++).toBe(18446744073709551615n);
        expect("" + n).toBe("18446744073709551616");
        const product = (n + 1n) * (n - 1n);
        expect(product).toBe((1n << 128n) - 1n);
        expect(-product / (n + 2n)).toBe(2n - n);
        expect(-product % (n + 2n)).toBe(-3n);
        expect(-5n >> 1n).toBe(-3n);
        expect(~n & -1n).toBe(-n - 1n);
        expect(BigInt.asUintN(64, -1n)).toBe(n - 1n);
        expect(BigInt.asIntN(65, n)).toBe(-n);
        expect(() => 1n / 0n).toThrow(RangeError);
        expect(() => 2n ** -1n).toThrow(RangeError);
        expect(() => 1n >>> 1n).toThrow(TypeError);
        expect(() => 1n << n).toThrow(RangeError);
    });

    test("large integer strings remain comparable and require valid digits", () => {
        const large = "9".repeat(5000);
        expect(large > 0n).toBe(true);
        expect(0n > "-" + large).toBe(true);
        expect(large + "x" >= 0n).toBe(false);
        expect(0n == large + "x").toBe(false);
        expect(() => BigInt(large + "x")).toThrow(SyntaxError);
        expect(BigInt(large).toString()).toBe(large);
        expect(1n << 20000n).toBe(2n ** 20000n);
        expect(BigInt.asUintN(20000, -1n)).toBe((1n << 20000n) - 1n);
    });

    test("number formatting uses the binary value and specified precision", () => {
        expect((0.5).toFixed(0)).toBe("1");
        expect((2.5).toFixed(0)).toBe("3");
        expect((1.005).toFixed(2)).toBe("1.00");
        expect((-0.0000001).toFixed(2)).toBe("-0.00");
        expect((123.456).toExponential(2)).toBe("1.23e+2");
        expect((0).toExponential()).toBe("0e+0");
        expect((1e21).toPrecision(3)).toBe("1.00e+21");
        expect((0.000123).toPrecision(2)).toBe("0.00012");
        expect((123456).toPrecision(2)).toBe("1.2e+5");
        expect(Math.imul(0xffffffff, 5)).toBe(-5);
        expect(Math.clz32(1)).toBe(31);
        expect(Math.fround(5.5)).toBe(5.5);
        expect(Math.hypot(3, 4)).toBe(5);
    });

    test("number methods convert their arguments alike for every kind of value", () => {
        expect((255).toString(16)).toBe("ff");
        expect((255).toString(undefined)).toBe("255");
        expect((255).toString(2.9)).toBe("11111111");
        expect((255).toString("16")).toBe("ff");
        expect(new Number(255).toString(16)).toBe("ff");
        expect(() => (255).toString(1)).toThrow(RangeError);
        expect(() => (255).toString(37)).toThrow(RangeError);
        expect((1.5).toFixed()).toBe("2");
        expect((1.25).toFixed(NaN)).toBe("1");
        expect((1e21).toFixed(2)).toBe("1e+21");
        expect(() => (1).toFixed(101)).toThrow(RangeError);
        expect(() => (1).toFixed(-1)).toThrow(RangeError);
        expect((123.456).toPrecision()).toBe("123.456");
        expect((123.456).toPrecision(undefined)).toBe("123.456");
        expect(NaN.toPrecision(200)).toBe("NaN");
        expect(() => (1).toPrecision(NaN)).toThrow(RangeError);
        expect(() => (1).toPrecision(0)).toThrow(RangeError);
        expect(parseInt(1e21)).toBe(1);
        expect(parseInt(0.0000005)).toBe(5);
        expect(parseInt("0x1f")).toBe(31);
        expect(parseInt("1f", NaN)).toBe(1);
        expect(parseInt("z", 37)).toBe(NaN);
        expect(parseInt("Zz", 36)).toBe(1295);
        expect(parseInt("9007199254740993")).toBe(9007199254740992);
        expect(parseInt("  -12px", undefined)).toBe(-12);
        expect(parseInt({ toString() { return "7"; } })).toBe(7);
        expect(parseFloat(2.5e-7)).toBe(2.5e-7);
        expect(parseFloat("  .5e1x")).toBe(5);
    });

    test("URI encoding protects reserved characters according to its mode", () => {
        expect(encodeURIComponent("a b&c/é")).toBe("a%20b%26c%2F%C3%A9");
        expect(encodeURI("a b&c/é")).toBe("a%20b&c/%C3%A9");
        expect(decodeURIComponent("%E2%82%AC%26")).toBe("€&");
        expect(decodeURI("%E2%82%AC%26")).toBe("€%26");
        expect(() => decodeURIComponent("%C0%80")).toThrow(URIError);
    });

    test("legacy escapes use UTF-16 units and resume after malformed sequences", () => {
        expect(escape(unescape("%uD800"))).toBe("%uD800");
        expect(() => encodeURIComponent(unescape("%uD800"))).toThrow(URIError);
        expect(escape("@+~ÿĀ🚲")).toBe("@+%7E%FF%u0100%uD83D%uDEB2");
        expect(unescape("%u0%ff%uD83D%udeb2%U0041%")).toBe("%u0ÿ🚲%U0041%");
    });

    test("Math.sumPrecise sums exactly across cancellations, rounding ties, and iterator validation", () => {
        expect(Object.is(Math.sumPrecise([]), -0)).toBe(true);
        expect(Object.is(Math.sumPrecise([-0, -0]), -0)).toBe(true);
        expect(Object.is(Math.sumPrecise([-0, 0]), 0)).toBe(true);
        expect(Object.is(Math.sumPrecise([1, -1, -0]), 0)).toBe(true);
        expect(Math.sumPrecise([1e20, 1, -1e20])).toBe(1);
        expect(Math.sumPrecise([Number.MAX_VALUE, Number.MAX_VALUE, -Number.MAX_VALUE])).toBe(Number.MAX_VALUE);
        expect(Math.sumPrecise([Number.MIN_VALUE, Number.MIN_VALUE])).toBe(2 * Number.MIN_VALUE);
        // Round-to-nearest-even at 2^53: tie at +1 rounds to even (2^53), tie at +3 rounds to even (2^53 + 4).
        expect(Math.sumPrecise([2 ** 53, 1])).toBe(2 ** 53);
        expect(Math.sumPrecise([2 ** 53, 1, Number.MIN_VALUE])).toBe(2 ** 53 + 2);
        expect(Math.sumPrecise([2 ** 53 + 2, 1])).toBe(2 ** 53 + 4);
        // Overflow boundary: MAX_VALUE + 0.5 ulp(MAX_VALUE) ties to even (Infinity), minus MIN_VALUE stays finite.
        const halfMaxUlp = 2 ** 970;
        expect(Math.sumPrecise([Number.MAX_VALUE, halfMaxUlp])).toBe(Infinity);
        expect(Math.sumPrecise([Number.MAX_VALUE, halfMaxUlp, -Number.MIN_VALUE])).toBe(Number.MAX_VALUE);
        expect(Number.isNaN(Math.sumPrecise([NaN, 1]))).toBe(true);
        expect(Number.isNaN(Math.sumPrecise([Infinity, -Infinity]))).toBe(true);
        expect(Math.sumPrecise([Infinity, 1])).toBe(Infinity);
        expect(Math.sumPrecise([-Infinity, 1])).toBe(-Infinity);

        let closed = 0;
        const values = [NaN, "not-a-number"];
        let i = 0;
        const iterable = {
            [Symbol.iterator]() {
                return {
                    next() { return i < values.length ? { value: values[i++], done: false } : { done: true }; },
                    return() { closed++; return {}; }
                };
            }
        };
        expect(() => Math.sumPrecise(iterable)).toThrow(TypeError);
        expect(closed).toBe(1);
        expect(() => Math.sumPrecise()).toThrow(TypeError);
    });
});

describe("arguments objects", () => {
    test("sloppy arguments map parameters until their mapping is broken", () => {
        function mapped(first, second) {
            first = 5;
            arguments[1] = 6;
            return [arguments[0], second];
        }
        function unmapped(first) {
            Object.defineProperty(arguments, "0", { writable: false });
            first = 9;
            return arguments[0];
        }
        function deleted(first) {
            delete arguments[0];
            arguments[0] = 4;
            return first;
        }
        expect([mapped(1, 2), unmapped(1), deleted(1)]).toEqual([[5, 6], 1, 1]);
        expect((function (first) { arguments[0] = 2; return first; })()).toBe(undefined);
    });

    test("strict arguments do not map parameters and forbid callee", () => {
        function strict(first) { "use strict"; first = 5; arguments[0] = 7; return [first, arguments[0]]; }
        expect(strict(1)).toEqual([5, 7]);
        expect(() => (function () { "use strict"; return arguments.callee; })()).toThrow(TypeError);
        expect(() => (function () {}).caller).toThrow(TypeError);
    });
});
