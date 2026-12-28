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

test("a slash can start a statement after a control header but divides a call result", () => {
    const hits = [];
    for (const item of ["a", "b"])
        /a/.test(item) && hits.push(item);
    if (hits.includes("a")) /b/.test("b") && hits.push("b");
    expect(hits.join("")).toBe("ab");

    const methods = { if() { return 12; }, while() { return 8; } };
    expect(methods.if() / (2 + 1)).toBe(4);
    expect(methods?.while() / 2).toBe(4);
});

test("regular expressions can follow declarations while object and function expressions can be divided", () => {
    let hits = 0;
    function mark() { hits++; }
    /x/.test("x") && mark();
    if (hits) { mark(); }
    /y/.test("y") && mark();
    expect(hits).toBe(3);
    expect({ valueOf() { return 8; } } / 2).toBe(4);
    const quotient = function f() {} / 2;
    expect(Number.isNaN(quotient)).toBe(true);
});

test("an ordinary call to async keeps the surrounding parameter grammar", () => {
    function async(callback) { return callback(12); }
    let handler;
    expect(async(handler = (await) => await)).toBe(12);
});

test("template substitutions distinguish regex delimiters from division", () => {
    const matches = (pattern = /[)]/) => pattern.test(")");
    expect(matches()).toBe(true);
    const select = (value = `)${/=/.test("=")}`) => value;
    expect(select()).toBe(")true");
    let assigned;
    expect((assigned = `match=${/[}]/.test("}")}`) + "!").toBe("match=true!");
    const value = `value=${/"/.test("x")}`;
    expect(value).toBe("value=false");
    expect(`nested=${`${ /[}"/]{2}\/x/.test('}"/x') }`}/${12 / 3}`).toBe("nested=true/4");
    function read() {
        return `${ /* } */ 9
            / 3 }`;
    }
    expect(read()).toBe("3");
});

test("tagged templates cache site objects and handle sparse integer reads and substitutions", () => {
    function tag(strings, ...values) {
        return [strings, strings.raw.length, strings[0], strings[-0], values[0]];
    }
    const seen = [];
    for (let i = 0; i < 8; i++) {
        const [site, rawLen, first, zero, value] = tag`k${i}v${i * 2}`;
        seen.push(site);
        expect([rawLen, first, zero, value]).toEqual([3, "k", "k", i]);
        expect(Object.isFrozen(site) && Object.isFrozen(site.raw)).toBe(true);
    }
    expect(seen.every(site => site === seen[0])).toBe(true);

    const sparse = [];
    Object.defineProperty(sparse, 0, { value: "own", enumerable: true });
    Object.defineProperty(sparse, 2, { get() { return "getter"; } });
    const withProto = Object.create([, "proto"]);
    const plain = { 0: "numkey" };
    expect([sparse[0], sparse[2], withProto[1], plain[0]]).toEqual(["own", "getter", "proto", "numkey"]);

    const custom = { toString() { return "obj"; } };
    expect(`n=${42}:s=${"hi"}:u=${"é"}:o=${custom}`).toBe("n=42:s=hi:u=é:o=obj");
});
