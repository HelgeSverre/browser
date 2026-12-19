test("writes to nested array elements preserve the other fields", () => {
    const item = { name: "Ada", scores: [2, 3] };
    item.scores[1] = 5;
    expect(item).toEqual({ name: "Ada", scores: [2, 5] });
    expect(item.scores).not.toBe([2, 5]);
});

test("array methods preserve order and return independent results", () => {
    const values = [1, 2];
    values.push(3);
    expect(values.join("-")).toBe("1-2-3");
    expect(values.slice(-2).includes(2)).toBe(true);
    expect(values.map(n => n * 2).filter(n => n > 2)).toEqual([4, 6]);
    expect(values.some(n => n === 2)).toBe(true);
    expect(values).toEqual([1, 2, 3]);
});

test("string methods chain without changing the receiver", () => {
    expect(" A,B,C ".trim().toLowerCase().split(",")[1]).toBe("b");
    expect("hello".replace("ell", "ipp")).toBe("hippo");
});

test("string positions count UTF-16 code units even inside a surrogate pair", () => {
    const text = "é😀z";
    expect(text.charCodeAt(1)).toBe(0xD83D);
    expect(text.charCodeAt(2)).toBe(0xDE00);
    expect(text.codePointAt(1)).toBe(0x1F600);
    expect(text.codePointAt(2)).toBe(0xDE00);
    expect(text.charCodeAt(3)).toBe(122);
    const high = text[1], low = text.charAt(2);
    expect(high.charCodeAt(0)).toBe(0xD83D);
    expect(low).toBe("\uDE00");
    expect(String.fromCharCode(0xD83D)).toBe(high);
    expect(text.slice(2, 3)).toBe(low);
    expect(high + low).toBe("😀");
    expect("😀".split("")).toEqual([high, low]);
    expect([high, low].join("")).toBe("😀");
    expect([...("😀" + low)]).toEqual(["😀", low]);
    expect({ "\uD83D": 1, "\uFFFD": 2 }[new String(high)]).toBe(1);
    expect(high.concat(low).codePointAt(0)).toBe(0x1F600);
    expect(low === "\uFFFD").toBe(false);
    expect(high === low).toBe(false);
    for (const position of [-Infinity, -1, 4, Infinity]) {
        expect(text.charCodeAt(position)).toBe(NaN);
        expect(text.codePointAt(position)).toBe(undefined);
    }
});

test("String well-formedness detects and replaces each lone surrogate independently", () => {
    expect("".isWellFormed()).toBe(true);
    expect("abc😀é".isWellFormed()).toBe(true);
    expect("\uD800".isWellFormed()).toBe(false);
    expect("\uDC00".isWellFormed()).toBe(false);
    expect("\uDC00\uD800".isWellFormed()).toBe(false);
    expect("\uD83D\uDE00".isWellFormed()).toBe(true);
    expect("\uD800\uD800".toWellFormed()).toBe("\uFFFD\uFFFD");
    expect("\uDC00\uD800".toWellFormed()).toBe("\uFFFD\uFFFD");
    expect("\uD83D\uD83D\uDE00\uDE00".toWellFormed()).toBe("\uFFFD😀\uFFFD");
    expect(String.prototype.isWellFormed.call({ toString() { return "ok"; } })).toBe(true);
    expect(String.prototype.toWellFormed.call({ toString() { return "a\uD800b"; } })).toBe("a\uFFFDb");
    expect(() => String.prototype.isWellFormed.call(null)).toThrow(TypeError);
    expect(() => String.prototype.toWellFormed.call(undefined)).toThrow(TypeError);
    expect(() => String.prototype.isWellFormed.call(Symbol())).toThrow(TypeError);
    expect(() => String.prototype.toWellFormed.call(Symbol())).toThrow(TypeError);
});
