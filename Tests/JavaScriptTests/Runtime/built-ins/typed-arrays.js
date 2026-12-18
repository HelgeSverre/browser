describe("ArrayBuffer transfer", () => {
    for (const method of ["transfer", "transferToFixedLength"]) {
        test(method + " preserves bytes and detaches all source views", () => {
            const bytes = new Uint8Array([3, 8, 5]);
            const source = bytes.buffer;
            const data = new DataView(source);
            Object.defineProperty(source, "constructor", { get() { throw new Error("species"); } });
            const moved = source[method]();
            expect(moved).not.toBe(source);
            expect(moved.detached).toBe(false);
            expect(source.detached).toBe(true);
            expect(source.byteLength).toBe(0);
            expect(bytes.length).toBe(0);
            expect(bytes[0]).toBe(undefined);
            expect(() => data.getUint8(0)).toThrow(TypeError);
            expect(() => source[method]()).toThrow(TypeError);
            expect(Array.from(new Uint8Array(moved))).toEqual([3, 8, 5]);
            const shorter = moved[method](2.9);
            const longer = shorter[method](4);
            expect(Array.from(new Uint8Array(longer))).toEqual([3, 8, 0, 0]);
            expect(longer[method](0).detached).toBe(false);
        });

        test(method + " checks the receiver before length and attachment after conversion", () => {
            const move = ArrayBuffer.prototype[method];
            const source = new ArrayBuffer(2);
            expect(() => move.call({}, -1)).toThrow(TypeError);
            expect(() => move.call(source, -1)).toThrow(RangeError);
            expect(source.detached).toBe(false);
            let inner;
            const length = { valueOf() { inner = move.call(source); return 1; } };
            expect(() => move.call(source, length)).toThrow(TypeError);
            expect(inner.byteLength).toBe(2);
            expect(() => move.call(source, -1)).toThrow(RangeError);

            expect(inner.slice(2, 1).byteLength).toBe(0);
            inner.constructor = { [Symbol.species]: function(size) { return inner[method](size); } };
            expect(() => inner.slice(2, 1)).toThrow(TypeError);
            expect(inner.detached).toBe(true);
        });
    }
});

test("DataView checks attachment between offset and length conversion", () => {
    for (const offset of [0, 1]) {
        const buffer = new ArrayBuffer(2);
        const start = { valueOf() { buffer.transfer(); return offset; } };
        const length = { valueOf() { throw new Error("unexpected length conversion"); } };
        expect(() => new DataView(buffer, start, length)).toThrow(TypeError);
        expect(() => new DataView(buffer, -1)).toThrow(RangeError);
    }
});

describe("typed arrays", () => {
    test("only canonical numeric keys use typed element semantics", () => {
        const bytes = new Uint8Array(11);
        bytes["10"] = 258;
        expect(bytes[10]).toBe(2);
        for (const key of ["-0", "11", "4294967295", "1e+21"]) {
            bytes[key] = 7;
            expect(key in bytes).toBe(false);
        }
        for (const key of ["010", "1e1", "9007199254740993"]) {
            bytes[key] = 258;
            expect(bytes[key]).toBe(258);
        }
    });

    test("clamped stores round half to even across constructors, indexing and set", () => {
        const bytes = new Uint8ClampedArray([NaN, -Infinity, 0.5, 1.5, 2.5, Infinity]);
        expect(Array.from(bytes)).toEqual([0, 0, 0, 2, 2, 255]);
        bytes[1] = 3.5;
        bytes.set([254.5, 254.6, -2], 2);
        const tail = bytes.subarray(1);
        expect(tail.buffer).toBe(bytes.buffer);
        expect(tail instanceof Uint8ClampedArray).toBe(true);
        expect(Array.from(tail)).toEqual([4, 254, 255, 0, 255]);
    });

    test("16-bit views wrap values and share writes through subarrays", () => {
        const values = new Uint16Array([65537, 300]);
        expect(Array.from(values)).toEqual([1, 300]);
        expect(values.byteLength).toBe(4);
        const tail = values.subarray(1);
        const signed = new Int16Array(values.buffer);
        tail[0] = -32768.9;
        expect(signed[1]).toBe(-32768);
        signed.fill(-1);
        expect(Array.from(values)).toEqual([65535, 65535]);
        expect(Array.from(Int16Array.from([NaN, Infinity, -65537.5]))).toEqual([0, 0, -1]);
    });

    test("signed and unsigned words share native byte order and scaled offsets", () => {
        const littleEndian = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1;
        for (const [Signed, Unsigned, width, pattern] of [
            [Int8Array, Uint8Array, 1, 0x12],
            [Int16Array, Uint16Array, 2, 0x0102],
            [Int32Array, Uint32Array, 4, 0x01020304]
        ]) {
            const buffer = new ArrayBuffer(4 * width);
            const words = new Unsigned(buffer, width, 3);
            const signed = new Signed(buffer, width);
            const data = new DataView(buffer);
            const bits = width * 8;
            words[0] = pattern;
            signed.set([-1.9, 1.5 * 2 ** bits], 1);
            expect(data["getUint" + bits](width, littleEndian)).toBe(pattern);
            expect(data["getInt" + bits](2 * width, littleEndian)).toBe(-1);
            expect(words[1]).toBe(2 ** bits - 1);
            expect(signed[2]).toBe(-(2 ** (bits - 1)));
            expect(words.subarray(1).byteOffset).toBe(2 * width);
            expect(signed.byteLength).toBe(3 * width);
            expect(Signed.BYTES_PER_ELEMENT).toBe(width);
            expect(words.BYTES_PER_ELEMENT).toBe(width);
            expect(new Signed(2).byteLength).toBe(2 * width);
            if (width > 1) {
                expect(() => new Unsigned(buffer, 1, 1)).toThrow(RangeError);
                expect(() => new Signed(new ArrayBuffer(5))).toThrow(RangeError);
            }
            expect(() => new Unsigned(buffer, width, 4)).toThrow(RangeError);
            expect(() => new Signed(2 ** 53)).toThrow(RangeError);
        }
    });

    test("floating views share native bytes, preserve signed zero and copy NaNs", () => {
        const littleEndian = new Uint8Array(new Uint16Array([1]).buffer)[0] === 1;
        for (const [View, width] of [[Float16Array, 2], [Float32Array, 4], [Float64Array, 8]]) {
            const buffer = new ArrayBuffer(4 * width);
            const values = new View(buffer, width);
            const data = new DataView(buffer);
            values.fill(-0);
            values[1] = -1.5;
            expect(data["getFloat" + width * 8](2 * width, littleEndian)).toBe(-1.5);
            data["setFloat" + width * 8](3 * width, NaN, littleEndian);
            const copy = values.slice();
            expect(copy instanceof View).toBe(true);
            expect(copy.byteLength).toBe(3 * width);
            expect(Array.from(new Uint8Array(copy.buffer))).toEqual(Array.from(new Uint8Array(buffer, width)));
            values.subarray(1).set([Infinity, -Infinity]);
            expect(Array.from(values)).toEqual([-0, Infinity, -Infinity]);
            expect(1 / copy[0]).toBe(-Infinity);
            expect(copy[1]).toBe(-1.5);
            expect(Number.isNaN(copy[2])).toBe(true);
            expect(() => new View(buffer, 1)).toThrow(RangeError);
            expect(() => new View(new ArrayBuffer(width + 1))).toThrow(RangeError);
        }
    });

    test("floating stores round once to the destination precision", () => {
        const midpoint = 1 + 2 ** -11;
        const source = new Float64Array([midpoint, midpoint + 2 ** -40, 2 ** -25, -(2 ** -24), 65504, 65520]);
        expect(Array.from(new Float16Array(source))).toEqual([1, 1 + 2 ** -10, 0, -(2 ** -24), 65504, Infinity]);
        expect(new Float32Array([midpoint + 2 ** -40])[0]).toBe(midpoint);
        const data = new DataView(new ArrayBuffer(3));
        data.setFloat16(1, -1.5);
        expect(data.getUint16(1)).toBe(0xbe00);
        expect(data.getFloat16(1, true)).toBe(190 * 2 ** -24);
    });

    test("BigInt views preserve all 64 bits and wrap larger magnitudes", () => {
        const high = 1n << 63n;
        const signed = new BigInt64Array([high, -1n, (1n << 90n) + 3n]);
        const words = new BigUint64Array(signed.buffer);
        expect(Array.from(signed)).toEqual([-high, -1n, 3n]);
        expect(Array.from(words)).toEqual([high, 2n * high - 1n, 3n]);
        words[0] = -(1n << 80n) - 2n;
        expect(Object.getOwnPropertyDescriptor(signed, "0").value).toBe(-2n);
        words.set(signed.subarray(0, 2), 1);
        expect(Array.from(signed.slice(1))).toEqual([-2n, -1n]);
        const data = new DataView(signed.buffer);
        data.setBigInt64(1, -3n);
        expect(data.getBigUint64(1)).toBe(2n * high - 3n);
        expect(data.getBigInt64(1, true)).toBe(-(1n << 57n) - 1n);
    });

    test("BigInt elements use ToBigInt and reject mixed content even for empty views", () => {
        const values = BigUint64Array.from(["12", true, { valueOf() { return 7n; } }]);
        expect(Array.from(values)).toEqual([12n, 1n, 7n]);
        values.fill("-5", 1);
        expect(Array.from(new BigInt64Array(values))).toEqual([12n, -5n, -5n]);
        expect(() => { values[5] = 7; }).toThrow(TypeError);
        expect(() => values.fill(1)).toThrow(TypeError);
        expect(() => values.set(["x"])).toThrow(SyntaxError);
        expect(() => values.set(new Int8Array())).toThrow(TypeError);
        expect(() => new Uint32Array(new BigInt64Array())).toThrow(TypeError);
        values.constructor = { [Symbol.species]: Float64Array };
        expect(() => values.slice(1, 1)).toThrow(TypeError);
        expect(() => values.subarray(0, 0)).toThrow(TypeError);
    });

    test("set snapshots overlapping views but reads array-like properties in order", () => {
        const words = Uint32Array.from([4, -1, 7.5]);
        const bytes = new Uint8ClampedArray(words.buffer, 7, 3);
        bytes.set(words);
        expect(Array.from(bytes)).toEqual([4, 255, 7]);
        bytes.set({ length: 2, 0: 8, get 1() { return bytes[0]; } });
        expect(bytes[1]).toBe(8);
    });

    test("fill converts once before the bounds and writes only inside the view", () => {
        const bytes = new Uint8ClampedArray([1, 2, 3, 4, 5, 6]);
        const view = bytes.subarray(1, 5);
        const order = [];
        function arg(name, n) { return { valueOf() { order.push(name); return n; } }; }
        expect(view.fill(arg("value", 8.5), arg("start", -3.9), arg("end", -1))).toBe(view);
        expect(order).toEqual(["value", "start", "end"]);
        view.fill(255, 2, 1);
        view.fill(0, Infinity);
        expect(Array.from(bytes)).toEqual([1, 2, 8, 8, 5, 6]);
        expect(() => view.fill.call({}, 1)).toThrow(TypeError);
        expect(() => new Uint8Array(0).fill(Symbol())).toThrow(TypeError);

        const words = new Uint32Array(4);
        const signed = new Int32Array(words.buffer, 4, 2);
        signed.fill(-2.9);
        expect(Array.from(words)).toEqual([0, 4294967294, 4294967294, 0]);
    });

    test("slice copies an element range onto its own buffer", () => {
        const source = new Uint8Array([1, 2, 3, 4, 5, 6]);
        const copy = source.slice(1.75, -1);
        source[1] = 99;
        expect(copy.buffer === source.buffer).toBe(false);
        expect(copy.byteOffset).toBe(0);
        expect(Array.from(copy)).toEqual([2, 3, 4, 5]);
        expect(new Uint32Array(copy.buffer).length).toBe(1);
        expect(source.slice(4, 2).length).toBe(0);

        const words = new Int32Array([-5, 515, 3]);
        words.constructor = { [Symbol.species]: Uint8ClampedArray };
        const bytes = words.slice();
        expect(bytes instanceof Uint8ClampedArray).toBe(true);
        expect(Array.from(bytes)).toEqual([0, 255, 3]);
    });

    test("slice copies raw NaN bits forward when a species aliases the source", () => {
        const bits = new Uint16Array([0x7c01, 0, 0]);
        const values = new Float16Array(bits.buffer);
        values.constructor = {
            [Symbol.species]: function(length) { return new Float16Array(bits.buffer, 2, length); }
        };
        values.slice(0, 2);
        expect(Array.from(bits)).toEqual([0x7c01, 0x7c01, 0x7c01]);
    });
});
