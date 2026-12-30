describe("resizable ArrayBuffer", () => {
    test("resize keeps bytes, zeroes new ones and respects the maximum", () => {
        const buffer = new ArrayBuffer(2, { maxByteLength: 4 });
        const bytes = new Uint8Array(buffer);
        bytes.set([1, 2]);
        expect([buffer.resizable, buffer.byteLength, buffer.maxByteLength]).toEqual([true, 2, 4]);
        buffer.resize(4);
        expect(Array.from(bytes)).toEqual([1, 2, 0, 0]);
        bytes[3] = 9;
        buffer.resize(1);
        buffer.resize(4);
        expect(Array.from(bytes)).toEqual([1, 0, 0, 0]);
        expect(() => buffer.resize(5)).toThrow(RangeError);
        expect(() => new ArrayBuffer(3, { maxByteLength: 2 })).toThrow(RangeError);
        const fixed = new ArrayBuffer(3);
        expect([fixed.resizable, fixed.maxByteLength]).toEqual([false, 3]);
        expect(() => fixed.resize(1)).toThrow(TypeError);
    });

    test("transfer preserves resizability and transferToFixedLength drops it", () => {
        const moved = new ArrayBuffer(2, { maxByteLength: 4 }).transfer(3);
        expect([moved.resizable, moved.byteLength, moved.maxByteLength]).toEqual([true, 3, 4]);
        expect(() => moved.transfer(5)).toThrow(RangeError);
        const fixed = moved.transferToFixedLength();
        expect([fixed.resizable, fixed.byteLength, moved.maxByteLength]).toEqual([false, 3, 0]);
    });

    test("views track the length or go out of bounds and return", () => {
        const buffer = new ArrayBuffer(8, { maxByteLength: 16 });
        const tracking = new Uint16Array(buffer, 2);
        const fixed = new Uint16Array(buffer, 2, 3);
        const data = new DataView(buffer, 4);
        expect([tracking.length, fixed.length, data.byteLength]).toEqual([3, 3, 4]);
        buffer.resize(13);
        expect([tracking.length, tracking.byteLength, fixed.length, data.byteLength]).toEqual([5, 10, 3, 9]);
        buffer.resize(6);
        expect([tracking.length, fixed.length, fixed.byteOffset, data.byteLength]).toEqual([2, 0, 0, 2]);
        expect([fixed[0], 0 in fixed, Object.keys(tracking).length]).toEqual([undefined, false, 2]);
        expect(() => fixed.fill(1)).toThrow(TypeError);
        buffer.resize(1);
        expect([tracking.length, tracking.byteOffset]).toEqual([0, 0]);
        expect([data.byteLength, data.byteOffset]).toEqual([0, 0]);
        expect(() => data.setInt8(0, 1)).toThrow(TypeError);
        expect(() => data.getInt8(0)).toThrow(TypeError);
        buffer.resize(8);
        expect([tracking.length, fixed.length, fixed.byteOffset]).toEqual([3, 3, 2]);
        expect([data.byteLength, data.byteOffset]).toEqual([4, 4]);
        const fixedData = new DataView(buffer, 1, 2);
        buffer.transfer();
        expect([fixedData.byteLength, fixedData.byteOffset]).toEqual([0, 0]);
        expect(fixedData.buffer).toBe(buffer);
        expect(() => fixedData.getUint8(0)).toThrow(TypeError);
    });

    test("subarray keeps tracking, while iteration sees a resize", () => {
        const buffer = new ArrayBuffer(2, { maxByteLength: 4 });
        const bytes = new Uint8Array(buffer);
        const tail = bytes.subarray(1);
        const part = bytes.subarray(0, 2);
        const seen = [];
        for (const value of bytes) {
            seen.push(value);
            if (seen.length === 1) buffer.resize(4);
        }
        expect([seen.length, tail.length, part.length]).toEqual([4, 3, 2]);
        expect(() => Object.preventExtensions(bytes)).toThrow(TypeError);
    });

    test("methods tolerate a buffer that shrinks during argument conversion", () => {
        const shrinking = (length, value) => ({ valueOf() { buffer.resize(length); return value; } });
        let buffer = new ArrayBuffer(4, { maxByteLength: 4 });
        let bytes = new Uint8Array(buffer);
        bytes.set([1, 2, 3, 4]);
        expect(Array.from(bytes.fill(7, 0, shrinking(2, 4)))).toEqual([7, 7]);
        buffer = new ArrayBuffer(4, { maxByteLength: 4 });
        bytes = new Uint8Array(buffer);
        bytes.set([1, 2, 3, 4]);
        expect(Array.from(bytes.copyWithin(0, 1, shrinking(3, 4)))).toEqual([2, 3, 3]);
        buffer = new ArrayBuffer(4, { maxByteLength: 4 });
        bytes = new Uint8Array(buffer);
        bytes.set([1, 2, 3, 4]);
        expect(Array.from(bytes.with(0, shrinking(2, 9)))).toEqual([9, 2, 0, 0]);
    });
});
