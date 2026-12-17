describe("integer typed arrays", () => {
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

    test("signed and unsigned words share native byte order and scaled offsets", () => {
        const buffer = new ArrayBuffer(16);
        const words = new Uint32Array(buffer, 4, 3);
        const signed = new Int32Array(buffer, 4);
        const data = new DataView(buffer);
        words[0] = 0x01020304;
        const littleEndian = data.getUint8(4) === 4;
        signed.set([-1.9, 0x180000000], 1);
        expect(data.getUint32(4, littleEndian)).toBe(0x01020304);
        expect(data.getInt32(8, littleEndian)).toBe(-1);
        expect(words[1]).toBe(4294967295);
        expect(signed[2]).toBe(-2147483648);
        expect(words.subarray(1).byteOffset).toBe(8);
        expect(signed.byteLength).toBe(12);
        expect(Int32Array.BYTES_PER_ELEMENT).toBe(4);
        expect(new Int32Array(2).byteLength).toBe(8);
        expect(() => new Uint32Array(buffer, 1, 1)).toThrow(RangeError);
        expect(() => new Int32Array(new ArrayBuffer(5))).toThrow(RangeError);
        expect(() => new Uint32Array(buffer, 4, 4)).toThrow(RangeError);
        expect(() => new Int32Array(2 ** 31)).toThrow(RangeError);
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
});
