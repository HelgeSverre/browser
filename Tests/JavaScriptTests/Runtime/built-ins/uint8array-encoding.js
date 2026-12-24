describe("Uint8Array text conversions", () => {
    test("base64 round trips with both alphabets and optional padding", () => {
        // RFC 4648, section 10.
        for (const [text, encoded] of [["", ""], ["f", "Zg=="], ["fo", "Zm8="], ["foo", "Zm9v"], ["foob", "Zm9vYg=="]]) {
            const bytes = Uint8Array.from(text, character => character.charCodeAt(0));
            expect(bytes.toBase64()).toBe(encoded);
            expect(Array.from(Uint8Array.fromBase64(encoded))).toEqual(Array.from(bytes));
        }
        const bytes = new Uint8Array([251, 255]);
        expect(bytes.toBase64({ alphabet: "base64url", omitPadding: true })).toBe("-_8");
        expect(Array.from(Uint8Array.fromBase64(" -_\n8", { alphabet: "base64url" }))).toEqual([251, 255]);
        expect(() => Uint8Array.fromBase64("-_8=")).toThrow(SyntaxError);
        expect(() => bytes.toBase64({ alphabet: "other" })).toThrow(TypeError);
        expect(() => Uint8Array.prototype.toBase64.call(new Int8Array(1))).toThrow(TypeError);
    });

    test("lastChunkHandling decides about incomplete groups", () => {
        const decode = (text, lastChunkHandling) =>
            Array.from(Uint8Array.fromBase64(text, { lastChunkHandling }));
        expect(decode("Zm9vYg", "loose")).toEqual([102, 111, 111, 98]);
        expect(decode("Zm9vYg", "stop-before-partial")).toEqual([102, 111, 111]);
        expect(() => decode("Zm9vYg", "strict")).toThrow(SyntaxError);
        expect(decode("Zh==", "loose")).toEqual([102]);
        expect(() => decode("Zh==", "strict")).toThrow(SyntaxError);
        for (const text of ["Z", "Zg=", "Zg==Zg", "=", "Zm9*"]) {
            expect(() => decode(text, "loose")).toThrow(SyntaxError);
        }
    });

    test("set methods write whole groups that fit and keep bytes before an error", () => {
        const target = new Uint8Array(5);
        const view = target.subarray(1);
        expect(view.setFromBase64("Zm9vYmFy")).toEqual({ read: 4, written: 3 });
        expect(Array.from(target)).toEqual([0, 102, 111, 111, 0]);
        expect(() => view.setFromBase64("AQID!")).toThrow(SyntaxError);
        expect(Array.from(target)).toEqual([0, 1, 2, 3, 0]);
        expect(view.setFromHex("0a0B0c0d0e")).toEqual({ read: 8, written: 4 });
        expect(view.toHex()).toBe("0a0b0c0d");
        expect(Array.from(Uint8Array.fromHex("ff00"))).toEqual([255, 0]);
        expect(() => Uint8Array.fromHex("f")).toThrow(SyntaxError);
        expect(() => Uint8Array.fromHex("0g")).toThrow(SyntaxError);
        expect(() => Uint8Array.fromHex(10)).toThrow(TypeError);
    });
});
