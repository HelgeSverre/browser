// Runs `body` while `Array.prototype` has the accessor or data property `descriptor` at `index`.
function withPrototypeIndex(index, descriptor, body) {
    Object.defineProperty(Array.prototype, index, { ...descriptor, configurable: true });
    try {
        return body();
    } finally {
        delete Array.prototype[index];
    }
}

function range(count) {
    const list = [];
    for (let i = 0; i < count; i++) list.push(i);
    return list;
}

function keys(list) {
    return Object.keys(list).join() + "/" + list.length;
}

describe("array mutation", () => {
    test("a mixed sequence of edits matches the same edits through a proxy", () => {
        const list = range(40), proxy = new Proxy(range(40), {});
        let state = 7;
        const next = limit => (state = (state * 1103515245 + 12345) % 2147483648) % limit;
        const edits = [
            (a, x, y) => a.shift(),
            (a, x, y) => a.shift(),
            (a, x, y) => a.push(x),
            (a, x, y) => a.push(x, y, x),
            (a, x, y) => a.unshift(x),
            (a, x, y) => a.unshift(x, y),
            (a, x, y) => a.pop(),
            (a, x, y) => a.splice(0, x % 4).join(),
            (a, x, y) => a.splice(0, x % 3, y).join(),
            (a, x, y) => a.splice(x % 50, y % 4, x, y).join(),
            (a, x, y) => a.splice(x % 50, 2, x, y).join(),
            (a, x, y) => a.splice(-(x % 9), y % 3).join(),
            (a, x, y) => a.reverse().length,
            (a, x, y) => a.fill(x, y % 40, y % 40 + 3).length,
            (a, x, y) => a.copyWithin(x % 30, y % 30, y % 30 + 9).length,
            (a, x, y) => a.slice(x % 20, -(y % 9)).join(),
            (a, x, y) => a.concat([x, [y]], y).join(),
            (a, x, y) => [a.indexOf(x), a.indexOf(x, y % 9), a.lastIndexOf(x), a.includes(y)].join(),
            (a, x, y) => { a[a.length >> 1] = x; a[a.length] = y; },
            (a, x, y) => { a.length = Math.max(a.length - 1, 0); },
        ];
        for (let round = 0; round < 3000; round++) {
            const index = next(edits.length), x = next(60), y = next(60);
            const results = [edits[index](list, x, y), edits[index](proxy, x, y)];
            if (results[0] !== results[1] || list.join() !== proxy.join()) {
                expect([round, index, results[0], list.join()]).toEqual([round, index, results[1], proxy.join()]);
            }
        }
        expect(keys(list)).toBe(keys(proxy));
    });

    test("a queue keeps its order while it drains, refills and grows", () => {
        const queue = range(100);
        let expected = 0, added = 100;
        for (let round = 0; round < 2000; round++) {
            for (let i = 0; i < round % 7; i++) queue.push(added++);
            for (let i = 0; i < round % 5; i++) {
                if (queue.length) expect(queue.shift()).toBe(expected++);
            }
        }
        expect([queue[0], queue.at(-1), queue.length]).toEqual([expected, added - 1, added - expected]);
        while (queue.length) queue.shift();
        expect([queue.shift(), queue.length, queue[0]]).toEqual([undefined, 0, undefined]);
        queue.push("a", "b");
        expect(queue.shift()).toBe("a");
        expect([queue.pop(), queue.pop(), queue.unshift("c"), queue[0]]).toEqual(["b", undefined, 1, "c"]);
    });

    test("holes move with the elements and stay absent", () => {
        const holes = () => [0, , 2, , 4];
        const edit = body => { const list = holes(); body(list); return keys(list); };
        expect(edit(a => a.shift())).toBe("1,3/4");
        expect(edit(a => a.unshift("x"))).toBe("0,1,3,5/6");
        expect(edit(a => a.splice(0, 1))).toBe("1,3/4");
        expect(edit(a => a.splice(1, 1, "x", "y"))).toBe("0,1,2,3,5/6");
        expect(edit(a => a.reverse())).toBe("0,2,4/5");
        expect(edit(a => a.copyWithin(0, 1))).toBe("1,3,4/5");
        expect(edit(a => a.fill(9, 1, 2))).toBe("0,1,2,4/5");
        expect(keys(holes().splice(1, 3))).toBe("1/3");
        expect(keys(holes().slice(1, 4))).toBe("1/3");
        expect(keys([7].concat(holes(), 8))).toBe("0,1,3,5,6/7");
        expect([holes().indexOf(undefined), holes().includes(undefined), holes().join("-")]).toEqual([-1, true, "0--2--4"]);
        const trailing = [1, 2];
        trailing.length = 4;
        expect([trailing.shift(), keys(trailing)]).toEqual([1, "0/3"]);
        expect([trailing.unshift(1), keys(trailing)]).toEqual([4, "0,1/4"]);
        expect(keys(trailing.slice())).toBe("0,1/4");
        expect(keys(trailing.concat(3))).toBe("0,1,4/5");
        expect(keys(new Array(4).fill(1, 2))).toBe("2,3/4");
        expect(new Array(3).fill(1)).toEqual([1, 1, 1]);
    });

    test("holes read from the prototype, and new elements run its setters", () => {
        let writes = "";
        const accessor = { get() { return "get"; }, set(value) { writes += value; } };
        const result = withPrototypeIndex(2, accessor, () => {
            const shifted = [0, 1, , 3], first = shifted.shift();
            const longer = [0, 1], length = longer.unshift("x");
            const inserted = [0, 1];
            inserted.splice(1, 0, "y");
            const filled = new Array(3).fill("z");
            const dense = [0, 1, "own"];
            dense.shift();
            return [
                first, shifted[1], Object.hasOwn(shifted, 1), length, Object.hasOwn(longer, 2),
                Object.hasOwn(inserted, 2), Object.hasOwn(filled, 2), dense.join(), [0, 1, , 3].slice(1).join(),
                [0, 1, , 3].indexOf("get"), [0, 1, , 3].includes("get"), [0, 1, , 3].join(), [].concat([0, 1, , 3]).join(),
            ];
        });
        expect(result).toEqual([
            0, "get", true, 3, false, false, false, "1,own", "1,get,3", 2, true, "0,1,get,3", "0,1,get,3",
        ]);
        expect(writes).toBe("311z");
        withPrototypeIndex(1, { value: "fixed", writable: false }, () => {
            expect(() => [0].unshift(5)).toThrow(TypeError);
            expect(() => [0].splice(0, 0, 5)).toThrow(TypeError);
            expect(() => new Array(2).fill(5)).toThrow(TypeError);
            // An own element, and a new own property of a result, ignore the prototype.
            expect([[0, 1].fill(5).join(), [0, 1, 2].slice(1).join(), [0].concat([1]).join()]).toEqual(["5,5", "1,2", "0,1"]);
        });
        expect(Object.hasOwn([0].concat(1), 1)).toBe(true);
    });

    test("integrity levels and a fixed length reject the edits that they forbid", () => {
        const attempts = {
            shift: a => a.shift(),
            unshift: a => a.unshift(9),
            grow: a => a.splice(0, 0, 9),
            shrink: a => a.splice(0, 1),
            replace: a => a.splice(0, 1, 9),
            reverse: a => a.reverse(),
            fill: a => a.fill(9),
            copyWithin: a => a.copyWithin(0, 1),
        };
        const allowed = protect => Object.keys(attempts).filter(name => {
            const list = protect([1, 2, 3]);
            try {
                attempts[name](list);
                return true;
            } catch (error) {
                expect(error instanceof TypeError).toBe(true);
                return false;
            }
        }).join();
        const fixed = list => Object.defineProperty(list, "length", { writable: false });
        expect(allowed(Object.freeze)).toBe("");
        expect(allowed(Object.seal)).toBe("replace,reverse,fill,copyWithin");
        expect(allowed(Object.preventExtensions)).toBe("shift,shrink,replace,reverse,fill,copyWithin");
        expect(allowed(fixed)).toBe("reverse,fill,copyWithin");
        const frozen = Object.freeze([1, 2, 3]);
        try { frozen.shift(); } catch {}
        expect(frozen).toEqual([1, 2, 3]);
        const partly = fixed([1, 2, 3]);
        expect(() => partly.shift()).toThrow(TypeError);
        expect([partly.length, partly[0], partly[1], 2 in partly]).toEqual([3, 2, 3, false]);
        expect([frozen.slice(1), frozen.concat(4), frozen.indexOf(3)]).toEqual([[2, 3], [1, 2, 3, 4], 2]);
        const locked = Object.defineProperty([1, 2, 3], 1, { value: 2, writable: false, configurable: false });
        expect(() => locked.shift()).toThrow(TypeError);
        expect(locked).toEqual([2, 2, 3]);
    });

    test("species constructors receive the length and the copied elements", () => {
        const lengths = [];
        class Tracked extends Array {
            static get [Symbol.species]() {
                return function (length) {
                    lengths.push(length);
                    return Object.defineProperty({}, "length", { set(value) { lengths.push("=" + value); } });
                };
            }
        }
        const source = Tracked.of(1, 2, 3, 4);
        const removed = source.splice(1, 2), part = source.slice(1), joined = source.concat([5]);
        expect([Object.keys(removed).join(), removed[0], removed[1]]).toEqual(["0,1", 2, 3]);
        expect([part[0], joined[2], source.join()]).toEqual([4, 5, "1,4"]);
        expect(lengths).toEqual([2, "=2", 1, "=1", 0, "=3"]);

        // A species constructor can return an array with other contents, or the source itself.
        const using = (list, result) => {
            list.constructor = { [Symbol.species]: function () { return result; } };
            return list;
        };
        const reused = using([1, 2, 3], [7, 8, 9, 10]).slice(1);
        expect(reused).toEqual([2, 3]);
        expect(() => using([1, 2, 3], Object.preventExtensions([])).slice()).toThrow(TypeError);
        expect(() => using([1, 2, 3], Object.freeze([])).splice(0, 1)).toThrow(TypeError);
        const self = [1, 2, 3];
        using(self, self);
        expect(self.splice(1, 1) === self).toBe(true);
        expect([self.length, self[0]]).toEqual([2, 2]);

        // The constructor runs after the length has been read.
        const shrinking = [1, 2, 3, 4];
        shrinking.constructor = { [Symbol.species]: function () { shrinking.length = 1; return []; } };
        expect(keys(shrinking.slice(0, 3))).toBe("0/3");
        const cut = [1, 2, 3, 4];
        cut.constructor = { [Symbol.species]: function () { cut.length = 1; return []; } };
        expect([keys(cut.splice(0, 2)), cut.length]).toEqual(["0/2", 2]);
    });

    test("conversions may change the array while a method runs", () => {
        const during = (list, result) => ({ valueOf() { list.length = 1; return result; } });
        const spliced = [1, 2, 3];
        expect([keys(spliced.splice(during(spliced, 0), 2)), keys(spliced)]).toEqual(["0/2", "/1"]);
        const filled = [1, 2, 3];
        expect(keys(filled.fill(0, during(filled, 0)))).toBe("0,1,2/3");
        const copied = [1, 2, 3];
        expect(keys(copied.copyWithin(1, during(copied, 0)))).toBe("0,1/2");
        const searched = [1, 2, 3];
        expect(searched.indexOf(3, during(searched, 0))).toBe(-1);
        const joined = [{ toString() { joined.length = 2; return "x"; } }, 1, 2];
        expect(joined.join()).toBe("x,1,");
        const spread = [1, 2];
        Object.defineProperty(spread, Symbol.isConcatSpreadable, { get() { spread.push(3); return true; } });
        expect([0].concat(spread)).toEqual([0, 1, 2, 3]);
    });

    test("searches compare elements strictly, and includes finds NaN", () => {
        const list = [NaN, "1", 1, null, undefined, -0, 1];
        expect([list.indexOf(1), list.lastIndexOf(1), list.lastIndexOf(1, -2), list.indexOf(1, 3)]).toEqual([2, 6, 2, 6]);
        expect([list.indexOf(NaN), list.includes(NaN), list.indexOf(0), list.includes(undefined, 5)]).toEqual([-1, true, 5, false]);
    });

    test("array-like objects take the same edits", () => {
        const like = { length: 3, 0: "a", 2: "c" };
        const call = (name, ...values) => Array.prototype[name].apply(like, values);
        expect([call("shift"), like.length, 0 in like, like[1]]).toEqual(["a", 2, false, "c"]);
        expect([call("unshift", "x", "y"), Object.keys(like).join()]).toEqual([4, "0,1,3,length"]);
        expect([call("splice", 1, 2, "z"), like.length, like[1], like[2]]).toEqual([["y", ,], 3, "z", "c"]);
        expect([call("slice", 1), call("indexOf", "c"), call("join", "+")]).toEqual([["z", "c"], 2, "x+z+c"]);
        const full = { length: 2 ** 53 - 1 };
        expect(() => Array.prototype.unshift.call(full, 1)).toThrow(TypeError);
        expect(() => Array.prototype.splice.call(full, 0, 0, 1)).toThrow(TypeError);
    });
});
