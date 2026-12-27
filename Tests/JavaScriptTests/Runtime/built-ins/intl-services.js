describe("Intl services", () => {
    test("collation follows the locale and its options", () => {
        const sort = (locale, options, ...words) =>
            words.sort(new Intl.Collator(locale, options).compare).join(" ");
        expect(sort("de", {}, "z", "ä", "a")).toBe("a ä z");
        expect(sort("sv", {}, "z", "ä", "a")).toBe("a z ä");
        expect(sort("en", { numeric: true }, "a10", "a9", "a1")).toBe("a1 a9 a10");
        expect(sort("en-u-kn", {}, "a10", "a9")).toBe("a9 a10");
        expect(sort("en", { caseFirst: "upper" }, "a", "A")).toBe("A a");
        const equal = sensitivity =>
            ["a", "A", "á"].map(text => new Intl.Collator("en", { sensitivity }).compare("a", text) === 0);
        expect(equal("base").join()).toBe("true,true,true");
        expect(equal("accent").join()).toBe("true,true,false");
        expect(equal("case").join()).toBe("true,false,true");
        expect(equal("variant").join()).toBe("true,false,false");
        expect(new Intl.Collator("en", { ignorePunctuation: true }).compare("a-b", "ab")).toBe(0);
        expect("ä".localeCompare("z", "sv")).toBe(1);
        expect("ä".localeCompare("z", "de")).toBe(-1);
        const collator = Intl.Collator("de-u-co-phonebk-kn", { numeric: false });
        expect(JSON.stringify(collator.resolvedOptions())).toBe(
            '{"locale":"de-u-co-phonebk","usage":"sort","sensitivity":"variant","ignorePunctuation":false,' +
                '"collation":"phonebk","numeric":false,"caseFirst":"false"}'
        );
        expect(collator.compare).toBe(collator.compare);
    });

    test("display names cover each type and both fallbacks", () => {
        const name = (type, code, options) =>
            new Intl.DisplayNames("en", { type, ...options }).of(code);
        expect(name("region", "no")).toBe("Norway");
        expect(name("language", "nb")).toBe("Norwegian Bokmål");
        expect(name("language", "en-GB")).toBe("British English");
        expect(name("language", "pt-BR", { languageDisplay: "standard" })).toBe("Portuguese (Brazil)");
        expect(name("script", "latn")).toBe("Latin");
        expect(name("currency", "nok")).toBe("Norwegian Krone");
        expect(name("currency", "USD", { style: "narrow" })).toBe("$");
        expect(name("calendar", "gregory")).toBe("Gregorian Calendar");
        expect(name("dateTimeField", "month")).toBe("month");
        expect(name("region", "QX")).toBe("QX");
        expect(name("region", "QX", { fallback: "none" })).toBe(undefined);
        expect(name("calendar", "unknown-calendar")).toBe("unknown-calendar");
        expect(name("calendar", "unknown-calendar", { fallback: "none" })).toBe(undefined);
        expect(name("currency", "QQQ")).toBe("QQQ");
        expect(name("currency", "QQQ", { fallback: "none" })).toBe(undefined);
        expect(() => name("region", "Norway")).toThrow(RangeError);
        expect(() => new Intl.DisplayNames("en")).toThrow(TypeError);
    });

    test("lists join their items and report the parts", () => {
        const list = (options, ...items) => new Intl.ListFormat("en", options).format(items);
        expect(list({}, "a", "b", "c")).toBe("a, b, and c");
        expect(list({ type: "disjunction" }, "a", "b")).toBe("a or b");
        expect(list({ type: "unit", style: "narrow" }, "a", "b")).toBe("a b");
        expect(list({})).toBe("");
        expect(JSON.stringify(new Intl.ListFormat("en").formatToParts(["a", ""]))).toBe(
            '[{"type":"element","value":"a"},{"type":"literal","value":" and "},{"type":"element","value":""}]'
        );
        expect(() => new Intl.ListFormat("en").format([1])).toThrow(TypeError);
    });

    test("plural rules see the digits that would be shown", () => {
        const select = (locale, options, ...values) =>
            values.map(value => new Intl.PluralRules(locale, options).select(value)).join(" ");
        expect(select("en", {}, 0, 1, 2, 1.5, Infinity)).toBe("other one other other other");
        expect(select("en", { type: "ordinal" }, 1, 2, 3, 4, 11, 21)).toBe("one two few other other one");
        expect(select("en", { minimumFractionDigits: 1 }, 1)).toBe("other");
        expect(select("en", { maximumFractionDigits: 0 }, 1.2)).toBe("one");
        expect(select("pl", {}, 1, 2, 5)).toBe("one few many");
        expect(new Intl.PluralRules("en").selectRange(0, 1)).toBe("other");
        expect(new Intl.PluralRules("ar").resolvedOptions().pluralCategories.join()).toBe(
            "zero,one,two,few,many,other"
        );
        expect(() => new Intl.PluralRules("en").selectRange(1)).toThrow(TypeError);
    });

    test("relative times name the unit and its parts", () => {
        const format = (options, value, unit) =>
            new Intl.RelativeTimeFormat("en", options).format(value, unit);
        expect(format({}, -1, "day")).toBe("1 day ago");
        expect(format({ numeric: "auto" }, -1, "days")).toBe("yesterday");
        expect(format({}, 2, "week")).toBe("in 2 weeks");
        expect(format({ style: "short" }, 3, "month")).toBe("in 3 mo.");
        const parts = new Intl.RelativeTimeFormat("en").formatToParts(1234.5, "hour");
        expect(parts.map(part => `${part.type}:${part.value}:${part.unit}`).join("|")).toBe(
            "literal:in :undefined|integer:1:hour|group:,:hour|integer:234:hour|decimal:.:hour" +
                "|fraction:5:hour|literal: hours:undefined"
        );
        expect(() => format({}, 1, "decade")).toThrow(RangeError);
        expect(() => format({}, Infinity, "day")).toThrow(RangeError);
    });

    test("segments follow graphemes, words and sentences", () => {
        const split = (granularity, text) =>
            [...new Intl.Segmenter("en", { granularity }).segment(text)].map(part => part.segment).join("|");
        expect(split("grapheme", "e\u0301👩‍👧x")).toBe("e\u0301|👩‍👧|x");
        expect(split("word", "Hi, you")).toBe("Hi|,| |you");
        expect(split("sentence", "One. Two.")).toBe("One. |Two.");
        const segments = new Intl.Segmenter("en", { granularity: "word" }).segment("Hi, you");
        expect(JSON.stringify(segments.containing(5))).toBe(
            '{"segment":"you","index":4,"input":"Hi, you","isWordLike":true}'
        );
        expect(segments.containing(2).isWordLike).toBe(false);
        expect(segments.containing(7)).toBe(undefined);
        expect([...new Intl.Segmenter("en").segment("")].length).toBe(0);
    });

    test("locales expose their parts, options and likely subtags", () => {
        const locale = new Intl.Locale("en-latn-us-u-hc-h12", { calendar: "buddhist", numeric: true });
        expect(String(locale)).toBe("en-Latn-US-u-ca-buddhist-hc-h12-kn");
        expect([locale.language, locale.script, locale.region, locale.baseName].join()).toBe(
            "en,Latn,US,en-Latn-US"
        );
        expect([locale.calendar, locale.hourCycle, locale.numeric, locale.collation].join()).toBe(
            "buddhist,h12,true,"
        );
        expect(String(new Intl.Locale("zh").maximize())).toBe("zh-Hans-CN");
        expect(String(new Intl.Locale("zh-Hans-CN").minimize())).toBe("zh");
        expect(new Intl.NumberFormat(new Intl.Locale("de")).format(1.5)).toBe("1,5");
        expect(Intl.getCanonicalLocales(["EN-us", "en-US"]).join()).toBe("en-US");
        expect(() => new Intl.Locale("en", { region: "USA" })).toThrow(RangeError);
        expect(() => new Intl.Locale(1)).toThrow(TypeError);
        expect(() => Intl.Locale("en")).toThrow(TypeError);
    });

    test("supported values are sorted and complete for each key", () => {
        for (const [key, value] of [
            ["calendar", "gregory"],
            ["collation", "phonebk"],
            ["currency", "NOK"],
            ["numberingSystem", "latn"],
            ["timeZone", "Europe/Oslo"],
            ["unit", "liter"],
        ]) {
            const values = Intl.supportedValuesOf(key);
            expect(values.includes(value)).toBe(true);
            expect(values.join()).toBe([...new Set(values)].sort().join());
        }
        expect(() => Intl.supportedValuesOf("color")).toThrow(RangeError);
    });

    test("dates use the requested locale, zone and parts", () => {
        const date = new Date(Date.UTC(2001, 1, 3, 16, 5, 6));
        const plain = text => text.replace(/\s/g, " ");
        expect(plain(date.toLocaleString("en-US", { timeZone: "UTC" }))).toBe("2/3/2001, 4:05:06 PM");
        expect(date.toLocaleDateString("de-DE", { timeZone: "UTC" })).toBe("3.2.2001");
        expect(plain(date.toLocaleTimeString("en-US", { timeZone: "UTC" }))).toBe("4:05:06 PM");
        expect(plain(date.toLocaleDateString("en-US", { timeZone: "UTC", hour: "numeric" }))).toBe(
            "2/3/2001, 4 PM"
        );
        expect(new Date(NaN).toLocaleString()).toBe("Invalid Date");
        expect(() => date.toLocaleTimeString("en", { dateStyle: "short" })).toThrow(TypeError);
    });

    test("numbers carry units where the locale puts them", () => {
        const format = (locale, unit, value, options) =>
            new Intl.NumberFormat(locale, { style: "unit", unit, ...options }).format(value);
        expect(format("en", "liter", 5)).toBe("5 L");
        expect(format("en", "liter", 1, { unitDisplay: "long" })).toBe("1 liter");
        expect(format("en", "liter", -2.5, { unitDisplay: "long" })).toBe("-2.5 liters");
        expect(format("ja", "degree", 5, { unitDisplay: "narrow" })).toBe("5°");
        expect(format("de", "kilometer-per-hour", 1234, { unitDisplay: "long" })).toBe("1.234 Kilometer pro Stunde");
        expect(format("en", "meter", 12000, { notation: "compact" })).toBe("12K m");
        const speed = new Intl.NumberFormat("ja", { style: "unit", unit: "kilometer-per-hour", unitDisplay: "long" });
        expect(speed.formatToParts(8.5).map(part => part.type + ":" + part.value).join("|")).toBe(
            "unit:時速|integer:8|decimal:.|fraction:5|unit:キロメートル"
        );
        const options = speed.resolvedOptions();
        expect([options.style, options.unit, options.unitDisplay].join()).toBe("unit,kilometer-per-hour,long");
        expect(() => new Intl.NumberFormat("en", { style: "unit" })).toThrow(TypeError);
        for (const unit of ["parsec", "meter-per-", "meter-per-second-per-second"]) {
            expect(() => new Intl.NumberFormat("en", { unit })).toThrow(RangeError);
        }
    });
});
