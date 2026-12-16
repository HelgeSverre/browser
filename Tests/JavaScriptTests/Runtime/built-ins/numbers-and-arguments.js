describe("coercion and numeric formatting", () => {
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

    test("URI encoding protects reserved characters according to its mode", () => {
        expect(encodeURIComponent("a b&c/é")).toBe("a%20b%26c%2F%C3%A9");
        expect(encodeURI("a b&c/é")).toBe("a%20b&c/%C3%A9");
        expect(decodeURIComponent("%E2%82%AC%26")).toBe("€&");
        expect(decodeURI("%E2%82%AC%26")).toBe("€%26");
        expect(() => decodeURIComponent("%C0%80")).toThrow(URIError);
    });

    test("legacy escapes use UTF-16 units and resume after malformed sequences", () => {
        expect(escape("@+~ÿĀ🚲")).toBe("@+%7E%FF%u0100%uD83D%uDEB2");
        expect(unescape("%u0%ff%uD83D%udeb2%U0041%")).toBe("%u0ÿ🚲%U0041%");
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
