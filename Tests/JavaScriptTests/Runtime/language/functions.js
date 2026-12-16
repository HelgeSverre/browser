#!/usr/bin/env -S js --test
test("function declarations, expressions and arrows capture the surrounding scope", () => {
    function withOffset(offset) {
        function add(value) { return value + offset; }
        const twice = function (value) { return value * 2; };
        return value => twice(add(value));
    }
    const sum = (left, right) => left + right;
    expect(withOffset(3)(7)).toBe(20);
    expect(withOffset(4)(sum(3, 5))).toBe(24);
});

test("continue advances a for loop and break exits it", () => {
    let sum = 0;
    for (let i = 0; i < 10; i++) {
        if (i === 7) break;
        if (i % 2 === 0) continue;
        sum += i;
    }
    expect(sum).toBe(9);
    let count = 0;
    while (count < 3) count += 1;
    expect(count).toBe(3);
});
