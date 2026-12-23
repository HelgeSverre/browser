describe("Date", () => {
    test("time clipping, calendar conversion, and serialization use valid time values", () => {
        const leap = new Date(Date.UTC(2020, 1, 29, 12, 30, 45, 123));
        const rolled = new Date(2001, 0, 31);
        rolled.setMonth(1);
        expect(leap.toISOString()).toBe("2020-02-29T12:30:45.123Z");
        expect(leap.getUTCDay()).toBe(6);
        expect(Date.parse("1970-01-02T00:00:00Z")).toBe(86400000);
        expect(new Date(0).toUTCString()).toBe("Thu, 01 Jan 1970 00:00:00 GMT");
        expect(`${rolled.getMonth()}:${rolled.getDate()}`).toBe("2:3");
        // A Gregorian cycle is 400 years or 146097 days. Balance the calendar before TimeClip.
        expect(Date.UTC(1970 + 2500 * 400, 0, 1 - 2500 * 146097)).toBe(0);
        expect(new Date(8.64e15 + 1).getTime()).toBe(NaN);
        expect(Date.parse(new Date(1e12).toString())).toBe(1000000000000);
        expect(Date.parse(new Date(-1e12).toUTCString())).toBe(-1000000000000);
        expect(new Date(1999, 11).getFullYear()).toBe(1999);
        expect(new Date(99, 0).getFullYear()).toBe(1999);
        expect(JSON.stringify({ at: new Date(0) })).toBe('{"at":"1970-01-01T00:00:00.000Z"}');
        expect(typeof (new Date(0) + 1)).toBe("string");
        expect(new Date(5) - 2).toBe(3);
        expect(Object.prototype.toString.call(new Date(0))).toBe("[object Date]");
        expect(String(new Date(NaN))).toBe("Invalid Date");
        expect(() => new Date(NaN).toISOString()).toThrow(RangeError);
        expect(() => Date.prototype.getTime.call({})).toThrow(TypeError);
    });
});

describe("Date.parse", () => {
    test("numeric dates are local time with the month before the day", () => {
        const at = (...fields) => new Date(...fields).getTime();
        expect(Date.parse("01/02/2024 03:04:05")).toBe(at(2024, 0, 2, 3, 4, 5));
        expect(Date.parse("2024/1/31")).toBe(at(2024, 0, 31));
        expect(Date.parse("1/2/49")).toBe(at(2049, 0, 2));
        expect(Date.parse("1/2/50")).toBe(at(1950, 0, 2));
        expect(Date.parse("12/31/1999 11:05 PM")).toBe(at(1999, 11, 31, 23, 5));
        expect(Date.parse("12/31/1999 12:05 AM")).toBe(at(1999, 11, 31, 0, 5));
        expect(Date.parse("1/2/2024 3:04:05 GMT")).toBe(Date.UTC(2024, 0, 2, 3, 4, 5));
        for (const text of ["13/01/2024", "1/2/2024 25:00", "1/2/2024 13:00 PM", "1//2024", "1/2/3/4"]) {
            expect(Date.parse(text)).toBe(NaN);
        }
    });
});

describe("Intl.DateTimeFormat", () => {
    test("constructs formats with a selected zone and reports independent effective options", () => {
        const options = { timeZone: "UTC" };
        const called = Intl.DateTimeFormat("en-US", options);
        const constructed = new Intl.DateTimeFormat("en-US", { timeZone: "Europe/Oslo" });
        const selected = new Intl.DateTimeFormat(["zz-ZZ", "fr-FR"], { timeZone: "UTC" });
        const first = called.resolvedOptions();
        const second = called.resolvedOptions();
        const epoch = 23 * 60 * 60 * 1000;

        options.timeZone = "Europe/Oslo";
        expect(called.constructor).toBe(Intl.DateTimeFormat);
        expect(constructed.constructor).toBe(Intl.DateTimeFormat);
        expect(selected.resolvedOptions().locale).toBe("fr-FR");
        expect(first).not.toBe(second);
        expect(first.locale).toBe("en-US");
        expect(first.timeZone).toBe("UTC");
        expect(first.year).toBe("numeric");
        expect(first.month).toBe("numeric");
        expect(first.day).toBe("numeric");
        expect(called.format).toBe(called.format);
        expect(called.format(epoch)).toBe(called.format(new Date(epoch)));
        expect(called.format(epoch).length > 0).toBe(true);
        expect(constructed.format(epoch)).not.toBe(called.format(epoch));
        expect(() => new Intl.DateTimeFormat("en-US", { timeZone: "Invalid/Zone" })).toThrow(RangeError);
        expect(() => new Intl.DateTimeFormat("en_US")).toThrow(RangeError);
    });

    test("formats date components and offset time zone names into parts", () => {
        const instant = Date.UTC(2026, 11, 16, 23, 52, 19);
        const osloDate = new Intl.DateTimeFormat("en-US", {
            timeZone: "Europe/Oslo",
            year: "numeric",
            month: "numeric",
            day: "numeric",
        });
        const parts = osloDate.formatToParts(instant);
        const byType = Object.fromEntries(parts.map(p => [p.type, p.value]));
        expect(byType.year).toBe("2026");
        expect(byType.month).toBe("12");
        expect(byType.day).toBe("17");
        expect(parts.map(p => p.value).join("")).toBe(osloDate.format(instant));

        const offset = new Intl.DateTimeFormat("en-US", {
            timeZone: "Europe/Oslo",
            timeZoneName: "longOffset",
        });
        const zone = offset.formatToParts(instant).find(p => p.type === "timeZoneName");
        expect(zone && zone.value).toBe("GMT+01:00");
        expect(osloDate.formatToParts().length > 0).toBe(true);
        expect(() => Intl.DateTimeFormat.prototype.formatToParts.call({}, instant)).toThrow(TypeError);
    });
});

describe("regular expressions", () => {
    test("captures, lookarounds, flags, and string pattern methods agree", () => {
        const date = /(?<year>\d{4})-(?<month>\d\d)/u.exec("on 2024-05-17");
        const sticky = /o/y;
        const digitMatches = "a1b2".matchAll(/\d/g);
        sticky.lastIndex = 1;
        expect([date.index, date[1], date.groups.month]).toEqual([3, "2024", "05"]);
        expect(/^a.+?c$/m.test("x\nabbc")).toBe(true);
        expect("aBc".replace(/b/i, "[$&]")).toBe("a[B]c");
        expect("a1b22c".split(/\d+/)).toEqual(["a", "b", "c"]);
        expect("x-y_z".replace(/[-_](\w)/g, (all, character) => character.toUpperCase())).toBe("xYZ");
        expect(/(?<=\$)\d+(?!\d)/.exec("cost $42")[0]).toBe("42");
        expect(/(.)\1/.exec("hello")[0]).toBe("ll");
        expect(sticky.test("foo")).toBe(true);
        expect(/(.)/.exec("𝄞")[1]).toBe("\uD834");
        expect("𝄞".replace(new RegExp("\uD834"), "")).toBe("\uDD1E");
        expect(new RegExp("\uDD1E", "u").test("\uFFFD")).toBe(false);
        expect(sticky.lastIndex).toBe(2);
        expect(/\u{1F600}/u.test("\u{1F600}")).toBe(true);
        expect(/[\q{ab}c]/v.exec("xab")[0]).toBe("ab");
        expect([digitMatches.next().value[0], digitMatches.next().value[0]]).toEqual(["1", "2"]);
        expect(() => new RegExp("[")).toThrow(SyntaxError);
        expect(/(a)|(b)/.exec("b")[1]).toBe(undefined);
        expect("aaa".lastIndexOf("a")).toBe(2);
        expect("a,b".match(/[^,]+/g).length).toBe(2);
        expect(String(/a\/b/)).toBe("/a\\/b/");
        expect(/(?:a|ab)(?:c|bcd)(?:d*)/.exec("abcd")[0]).toBe("abcd");
        expect(/(a*)*/.exec("b")[1]).toBe(undefined);
        expect(/\p{Lu}+/u.exec("abCDe")[0]).toBe("CD");
        expect(/^\p{Changes_When_Casefolded}\p{Changes_When_Casemapped}$/u.test("Az")).toBe(true);
        expect(/^\p{EComp}\p{ExtPict}$/v.test("5🌸")).toBe(true);
        expect(() => new RegExp("\\p{Changes_When_Case_Folded}", "u")).toThrow(SyntaxError);
    });

    test("Unicode string properties use longest matches and backtrack across set operations", () => {
        expect(/\p{RGI_Emoji}/v.exec("x👩‍🚀y")[0]).toBe("👩‍🚀");
        expect(/^(\p{RGI_Emoji})\u200D🚀$/v.exec("👩‍🚀")[1]).toBe("👩");
        expect(/(?<=\p{RGI_Emoji_Flag_Sequence})!$/v.test("🇳🇴!")).toBe(true);
        expect(/^[\p{RGI_Emoji}&&\q{👩‍🚀|ab}]$/v.test("👩‍🚀")).toBe(true);
        expect(/^[\p{Basic_Emoji}&&\q{\u24dc\ufe0f}]$/iv.test("\u24c2\ufe0f")).toBe(true);
        expect(/^([\q{ab|abc|}])c$/v.exec("abc")[1]).toBe("ab");
        expect(/^[\p{RGI_Emoji}--\p{Basic_Emoji}]$/v.test("👩")).toBe(false);
        expect(/^[^\p{RGI_Emoji}&&\p{ASCII}]$/v.test("x")).toBe(true);
        expect(() => new RegExp("\\p{Basic_Emoji}", "u")).toThrow(SyntaxError);
        expect(() => new RegExp("\\P{Basic_Emoji}", "v")).toThrow(SyntaxError);
        expect(() => new RegExp("[^\\p{Basic_Emoji}--\\p{Basic_Emoji}]", "v")).toThrow(SyntaxError);
    });

    test("Unicode script extensions replace the default script set for shared characters", () => {
        expect(/^\p{Script=Common}\p{sc=Inherited}$/u.test("\u30FC\u3099")).toBe(true);
        expect(/^\p{scx=Kana}\p{Script_Extensions=Hiragana}$/v.test("\u30FC\u3099")).toBe(true);
        expect(/^\P{scx=Zyyy}\P{scx=Qaai}$/u.test("\u30FC\u3099")).toBe(true);
        expect(/^[\p{sc=Deseret}&&\p{scx=Dsrt}]$/v.test("\u{10400}")).toBe(true);
        expect(/\p{sc=Unknown}/u.test("\u{10FFFF}")).toBe(true);
        for (const name of ["Latin", "Script", "sc=latin", "Scx=Latn", "sc=Kana", "scx=Not_A_Script"]) {
            expect(() => new RegExp("\\p{" + name + "}", "u")).toThrow(SyntaxError);
        }
    });

    test("case folding applies to Unicode captures and backreferences", () => {
        expect([/(𐐀)\1/iu.test("𐐀𐐨"), /(𐐀)\1/iv.test("𐐀𐐨"),
            /(?<=\1(𐐀))x/iu.test("𐐀𐐨x"), /(?<=\1(𐐀))x/iu.test("b𐐨x")])
            .toEqual([true, true, true, false]);
    });

    test("RegExp.escape encodes initial alphanumerics, syntax, punctuators, whitespace, and lone surrogates", () => {
        expect(RegExp.escape("")).toBe("");
        expect(RegExp.escape("abc123")).toBe("\\x61bc123");
        expect(RegExp.escape("0_9")).toBe("\\x30_9");
        expect(RegExp.escape("_abc")).toBe("_abc");
        expect(RegExp.escape("^$\\.*+?()[]{}|/")).toBe("\\^\\$\\\\\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|\\/");
        expect(RegExp.escape("\t\n\v\f\r")).toBe("\\t\\n\\v\\f\\r");
        expect(RegExp.escape(" ,-=\u00A0\u2028\u2029\uFEFF")).toBe("\\x20\\x2c\\x2d\\x3d\\xa0\\u2028\\u2029\\ufeff");
        expect(RegExp.escape("\uD800😀\uDFFF")).toBe("\\ud800😀\\udfff");
        for (const sample of ["a+b/c", "0[x](y){1}", " \t\n\r\u2028", "😀,;=<>\"'`~"]) {
            expect(new RegExp("^" + RegExp.escape(sample) + "$", "v").test(sample)).toBe(true);
        }
        for (const nonString of [undefined, null, 1, {}, new String("a"), Symbol()]) {
            expect(() => RegExp.escape(nonString)).toThrow(TypeError);
        }
    });
});

describe("templates, Reflect, and JSON", () => {
    test("tagged templates preserve raw strings and reuse a template object", () => {
        function tag(strings, first, second) { return [strings.raw.join("|"), first, second, Object.isFrozen(strings)]; }
        function site() { return (strings => strings)`x`; }
        expect([tag`a\n${1}b${2}`, site() === site(), (strings => strings.raw[0])`\unicode`])
            .toEqual([["a\\n|b|", 1, 2, true], true, "\\unicode"]);
    });

    test("Reflect and JSON use descriptors, revivers, and serialization hooks", () => {
        const object = {};
        const reflected = [Reflect.defineProperty(object, "a", { value: 1 }), Reflect.set(object, "a", 2),
            Reflect.has(object, "a"), Reflect.ownKeys(object).length, Reflect.apply(Math.max, null, [1, 3])];
        const constructed = Reflect.construct(function () { this.target = new.target; }, [], Array);
        const parsed = JSON.parse("[1,2,3]", (key, value) => typeof value === "number" ? value * 2 : value);
        expect(reflected).toEqual([true, false, true, 1, 3]);
        const record = { a: [1, "x", null, undefined], b: { toJSON() { return 2; } } };
        expect(JSON.stringify(record)).toBe('{"a":[1,"x",null,null],"b":2}');
        expect(parsed).toEqual([2, 4, 6]);
        const lone = "\uD800";
        expect(JSON.parse('"' + lone + '"')).toBe(lone);
        expect(JSON.stringify({[lone]: lone})).toBe('{"\\ud800":"\\ud800"}');
        expect(JSON.stringify("\uDF06\uD834\uDF06\uD834")).toBe('"\\udf06𝌆\\ud834"');
        expect(JSON.stringify([0], null, "         𝄞")).toBe("[\n         \uD8340\n]");
        const cycle = {};
        cycle.self = cycle;
        expect(() => JSON.stringify(cycle)).toThrow(TypeError);
        expect(constructed.target).toBe(Array);
        expect(JSON.stringify([1, { a: 2 }], null, 1)).toBe("[\n 1,\n {\n  \"a\": 2\n }\n]");
        expect(() => JSON.parse("{a:1}")).toThrow(SyntaxError);
    });
});
