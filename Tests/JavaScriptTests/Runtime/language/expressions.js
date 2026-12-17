describe("operators", () => {
    test("precedence and coercion", () => {
        expect(1 + 2 * 3).toBe(7);
        expect("answer=" + 42).toBe("answer=42");
        expect("4" * 2 + true).toBe(9);
        expect(10 % 4).toBe(2);
    });

    test("bitwise conversion and assignment", () => {
        expect(5 & 3).toBe(1);
        expect(1 << 4 | 3).toBe(19);
        expect(~0).toBe(-1);
        let value = 8;
        expect(value &= 3).toBe(0);
        expect(value).toBe(0);
    });

    test("optional chains skip arguments and use the nullish fallback", () => {
        let count = 1;
        const missing = null;
        expect(missing?.title ?? (false ? "no" : "fallback")).toBe("fallback");
        expect(missing?.(++count)).toBe(undefined);
        expect(count++).toBe(1);
        expect(++count).toBe(3);
    });
});

test("Unicode escapes and template substitutions", () => {
    expect("\u0041\u{1F600}").toBe("A😀");
    expect("\x41").toBe("A");
    expect("\uD83D\uDED2").toBe("🛒");
    const name = "Ada";
    expect(`Hello, ${name}! \uD83D\uDED2`).toBe("Hello, Ada! 🛒");
});

test("template substitutions distinguish regex delimiters from division", () => {
    const value = `value=${/"/.test("x")}`;
    expect(value).toBe("value=false");
    expect(`nested=${`${ /[}"/]{2}\/x/.test('}"/x') }`}/${12 / 3}`).toBe("nested=true/4");
    function read() {
        return `${ /* } */ 9
            / 3 }`;
    }
    expect(read()).toBe("3");
});
