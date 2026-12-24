test("HTML string methods quote their attribute and trim aliases share a function", () => {
    expect("a".anchor('x"y')).toBe('<a name="x&quot;y">a</a>');
    expect("a".link("u")).toBe('<a href="u">a</a>');
    expect("a".fontcolor("red") + "b".fontsize(7)).toBe('<font color="red">a</font><font size="7">b</font>');
    expect("a".bold() + "a".italics() + "a".fixed()).toBe("<b>a</b><i>a</i><tt>a</tt>");
    expect(() => String.prototype.sub.call(null)).toThrow(TypeError);
    expect(String.prototype.trimLeft).toBe(String.prototype.trimStart);
    expect(String.prototype.trimRight).toBe(String.prototype.trimEnd);
});

test("RegExp statics describe the last successful match", () => {
    /(b)(c)?(d)/.exec("abde");
    /missing/.test("abde");
    expect([RegExp.$1, RegExp.$2, RegExp.$3, RegExp.$4]).toEqual(["b", "", "d", ""]);
    expect([RegExp.lastMatch, RegExp.lastParen, RegExp.leftContext, RegExp.rightContext])
        .toEqual(["bd", "d", "a", "e"]);
    expect([RegExp["$&"], RegExp["$+"], RegExp["$`"], RegExp["$'"]]).toEqual(["bd", "d", "a", "e"]);
    expect(RegExp.input).toBe("abde");
    RegExp.input = 12;
    expect(RegExp.$_).toBe("12");
    "1-2".replace(/(\d)-(\d)/, "");
    expect(RegExp.$2).toBe("2");
    class Pattern extends RegExp {}
    expect(() => Pattern.$1).toThrow(TypeError);
    new Pattern("(x)").exec("x");
    expect(() => RegExp.$1).toThrow(TypeError);
    /(y)/.exec("y");
    expect(RegExp.$1).toBe("y");
});
