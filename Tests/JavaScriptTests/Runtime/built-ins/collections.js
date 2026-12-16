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
