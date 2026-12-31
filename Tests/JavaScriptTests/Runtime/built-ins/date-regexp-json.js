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

describe("Temporal", () => {
    test("zoned differences retain the clock remainder after counting whole months", () => {
        const start = Temporal.ZonedDateTime.from("2024-01-15T00:00Z[UTC]");
        const end = Temporal.ZonedDateTime.from("2024-02-15T01:00Z[UTC]");
        const options = { largestUnit: "month" };
        expect(start.until(end, options).toString()).toBe("P1MT1H");
        expect(end.since(start, options).toString()).toBe("P1MT1H");
        expect(start.since(end, options).toString()).toBe("-P1MT1H");
    });

    test("the two sides of a clock change use the same transition instant", () => {
        const before = Temporal.ZonedDateTime.from("2024-03-09T12:00[America/New_York]");
        const after = before.add({ days: 1 });
        expect(after.hour).toBe(12);
        expect(before.until(after, { largestUnit: "hour" }).hours).toBe(23);
        expect(before.until(after, { largestUnit: "day" }).days).toBe(1);
        expect(after.hoursInDay).toBe(23);
        const transition = before.getTimeZoneTransition("next");
        expect(transition.toInstant().toString()).toBe("2024-03-10T07:00:00Z");
        expect(after.getTimeZoneTransition("previous").equals(transition)).toBe(true);
        expect(transition.subtract({ nanoseconds: 1 }).getTimeZoneTransition("next").equals(transition)).toBe(true);
        expect(transition.add({ nanoseconds: 1 }).getTimeZoneTransition("previous").equals(transition)).toBe(true);
    });

    test("zone aliases compare by primary identifier and offsets retain their input precision", () => {
        const eastern = new Temporal.ZonedDateTime(0n, "us/eastern");
        expect(eastern.timeZoneId).toBe("US/Eastern");
        expect(eastern.equals(eastern.withTimeZone("America/New_York"))).toBe(true);
        expect(eastern.equals(eastern.withTimeZone("-05:00"))).toBe(false);
        const date = "1900-01-01T12:00";
        const zone = "[Europe/Paris]";
        const paris = Temporal.ZonedDateTime.from(date + "+00:09" + zone);
        expect(paris.offset).toBe("+00:09:21");
        expect(paris.toString()).toBe(date + ":00+00:09" + zone);
        expect(() => Temporal.ZonedDateTime.from(date + "+00:09:00" + zone)).toThrow(RangeError);
    });

    test("calendar fields distinguish eras, leap months, and constrained month ends", () => {
        const bce = Temporal.PlainDate.from({ calendar: "gregory", era: "bce", eraYear: 1, month: 2, day: 29 });
        expect(bce.year).toBe(0);
        expect(bce.eraYear).toBe(1);
        expect(bce.with({ era: "ce", eraYear: 2 }).day).toBe(28);
        expect(() => bce.with({ year: 2, era: "ce", eraYear: 1 })).toThrow(RangeError);
        const adar = new Temporal.PlainDate(2024, 2, 15, "hebrew");
        expect(adar.monthCode).toBe("M05L");
        expect(adar.month).toBe(6);
        expect(adar.monthsInYear).toBe(13);
        expect(adar.add({ months: 1 }).monthCode).toBe("M06");
        const thai = Temporal.PlainDate.from({ calendar: "buddhist", year: 2566, month: 2, day: 31 });
        expect(thai.toString()).toBe("2023-02-28[u-ca=buddhist]");
    });

    test("out-of-range calendar fields and month arithmetic cannot wrap into valid dates", () => {
        expect(() => Temporal.PlainDate.from({ calendar: "persian", year: 1e9, month: 1, day: 1 }))
            .toThrow(RangeError);
        for (const calendar of ["indian", "persian"]) {
            const start = new Temporal.PlainDate(2024, 1, 15, calendar);
            expect(() => start.add({ months: 140000000 })).toThrow(RangeError);
        }
    });

    test("partial dates preserve the source calendar and the ISO reference date", () => {
        const date = new Temporal.PlainDate(2024, 2, 15, "hebrew");
        expect(Temporal.PlainYearMonth.from(date).equals(date.toPlainYearMonth())).toBe(true);
        expect(Temporal.PlainMonthDay.from(date).equals(date.toPlainMonthDay())).toBe(true);
        const leap = new Temporal.PlainMonthDay(2, 29, "gregory", 2000);
        expect(leap.toString({ calendarName: "never" })).toBe("2000-02-29");
        expect(leap.toPlainDate({ era: "ce", eraYear: 2023 }).day).toBe(28);
        expect(new Temporal.PlainYearMonth(2010, 5, "gregory", 16).toString({ calendarName: "never" }))
            .toBe("2010-05-16");
        const yearMonth = date.toPlainYearMonth();
        expect(yearMonth.toLocaleString("en-US-u-ca-hebrew"))
            .toBe(yearMonth.toLocaleString("en-US", { calendar: "hebrew" }));
        expect(() => yearMonth.toLocaleString("en-US-u-ca-hebrew", { calendar: "gregory" })).toThrow(RangeError);
        expect(Temporal.PlainMonthDay.from("+999999-03-02").toString()).toBe("03-02");
    });

    test("durations localize unit lists and fractional seconds with a single sign", () => {
        const duration = Temporal.Duration.from("-PT1H2M3.004S");
        expect(duration.toLocaleString("en-US", { style: "digital" })).toBe("-1:02:03.004");
        expect(duration.toLocaleString("en-US", { style: "digital", fractionalDigits: 2 })).toBe("-1:02:03.00");
        expect(Temporal.Duration.from("PT1H2M").toLocaleString("en-US", { style: "long" }))
            .toBe("1 hour, 2 minutes");
        // The Arabic dual form already expresses the count.
        expect(Temporal.Duration.from("P2D").toLocaleString("ar-EG", { style: "long" })).toBe("يومان");
        expect(() => duration.toLocaleString("en-US", { hours: "numeric", seconds: "long" })).toThrow(RangeError);
    });

    test("epoch nanoseconds use BigInt coercion and retain the precision of the input", () => {
        expect(new Temporal.Instant("0x10").epochNanoseconds).toBe(16n);
        expect(new Date(-1).toTemporalInstant().epochNanoseconds).toBe(-1000000n);
        expect(() => Temporal.Instant.fromEpochNanoseconds("1" + "0".repeat(100))).toThrow(RangeError);
        expect(() => new Temporal.PlainDate(1e100, 2, 1)).toThrow(RangeError);
        expect(() => new Temporal.Duration(0, 0, 0, 0, 1.25)).toThrow(RangeError);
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
    test("Temporal wall times and instants use the selected time zone on the given date", () => {
        const options = { timeZone: "America/New_York", hour: "2-digit", minute: "2-digit", hourCycle: "h23" };
        const format = new Intl.DateTimeFormat("en-GB", options);
        for (const [date, offset] of [["2024-01-12", "-05:00"], ["2024-07-12", "-04:00"]]) {
            const wall = Temporal.PlainDateTime.from(date + "T09:15");
            const instant = Temporal.Instant.from(date + "T09:15" + offset);
            expect(format.format(wall)).toBe("09:15");
            expect(format.format(instant)).toBe(format.format(wall));
            expect(format.formatToParts(wall).find(part => part.type === "hour").value).toBe("09");
            expect(wall.toLocaleString("en-GB", options)).toBe("09:15");
            expect(instant.toLocaleString("en-GB", options)).toBe("09:15");
        }
        const gap = Temporal.PlainDateTime.from("2024-03-10T02:15");
        expect(format.format(gap)).toBe("02:15");
        expect(() => format.format(Temporal.PlainDate.from("2024-03-10"))).toThrow(TypeError);
        expect(() => format.format(new Temporal.Duration())).toThrow(TypeError);
        expect(() => format.format(new Temporal.ZonedDateTime(0n, "UTC"))).toThrow(TypeError);
    });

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

    test("each match result is a new array with only its own properties", () => {
        const word = /(\w)(\w)?/g;
        const first = word.exec("ab c");
        first.extra = 1;
        first.push("x");
        first.index = 99;
        for (let i = 0; i < 50; i++) {
            const dropped = /x(y)?/.exec("zx");
            dropped.tag = i;
            dropped.push(i);
        }
        const second = word.exec("ab c");
        expect(second === first).toBe(false);
        expect([second.index, second.length, second[0], second[1], second[2], second.input, second.groups])
            .toEqual([3, 3, "c", "c", undefined, "ab c", undefined]);
        expect(Object.keys(second)).toEqual(["0", "1", "2", "index", "input", "groups"]);
        expect([first.index, first.length, first.extra, second.extra, second.tag]).toEqual([99, 4, 1, undefined, undefined]);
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
