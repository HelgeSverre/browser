import Networking
import Testing

@Suite struct StructuredFieldTests {
    @Test func tokenListsSeparateAbsenceFromAnExplicitReset() {
        #expect(StructuredField.tokenList([]) == nil)
        #expect(StructuredField.tokenList(["  "]) == [])
        #expect(
            StructuredField.tokenList([" Example;x=\"a,b\"; y=?0\t, *B", "third"]) == [
                "Example", "*B", "third",
            ]
        )
        for lines in [["a", ""], ["a,", "b"], ["a,,b"], ["a, (b)"], ["a, \"b\""], ["a;=x"], ["a;flag="]] {
            #expect(StructuredField.tokenList(lines) == nil)
        }
    }

    @Test func dictionaryMembersKeepTheirShapeAndUseTheLastDefinition() throws {
        let fields = try #require(
            StructuredField.dictionary([
                #"a=self, b=(), flag, c=*, d="self""#,
                #"a=(self;p "https://example.org" "a,b\"\\c");report-to=old;report-to=group"#,
            ])
        )
        let a = try #require(fields["a"])
        #expect(a.isInnerList)
        #expect(a.items == [.token("self"), .string("https://example.org"), .string("a,b\"\\c")])
        #expect(a.parameters == ["report-to": .token("group")])
        #expect(fields["b"]?.items == [])
        #expect(fields["flag"]?.items == [.boolean(true)])
        #expect(fields["c"]?.items == [.token("*")])
        #expect(fields["d"]?.isInnerList == false)
        #expect(fields["d"]?.items == [.string("self")])
    }

    @Test func unrelatedValuesMustStillBeValid() {
        let other = #"u=(123456789012345 -123456789012.345 @0 :YQ: %"%e2%82%ac")"#
        #expect(StructuredField.dictionary([other, "k=self"])?["k"]?.items == [.token("self")])
        for invalid in [
            "A=*", "a =*", "b= *", "b=(a\tb)", "a=(a(b))", "a=(x", "a;P", "a=1; p=()", "a=?2",
            "a=1234567890123456", "a=1234567890123.1", "a=1.0000", "a=@1.5", "a=:x:", "a=:a#b:",
            #"a="bad\q""#, #"a="café""#, #"a=%"%FF""#, #"a=%"%ff""#, "a=*,",
        ] {
            #expect(StructuredField.dictionary(["k=self", invalid]) == nil)
        }
    }

    @Test func stringsAndVersionsUsePrintableASCIIAndEscapeDelimiters() {
        #expect(StructuredField.boolean(true) == "?1")
        #expect(StructuredField.boolean(false) == "?0")
        #expect(StructuredField.stringList(["", "a;b"]) == #""", "a;b""#)
        #expect(
            StructuredField.versionedList([("A, B", "1"), ("c\"d", "2\\3")])
                == #""A, B";v="1", "c\"d";v="2\\3""#
        )
        for invalid in ["\r\n", "\t", "\u{7f}", "é"] {
            #expect(StructuredField.stringList(["ok", invalid]) == nil)
            #expect(StructuredField.versionedList([("ok", invalid)]) == nil)
        }
    }

    @Test func numericSerializationRoundsBeforeCheckingTheDecimalRange() {
        #expect(StructuredField.integer(-999_999_999_999_999) == "-999999999999999")
        #expect(StructuredField.integer(1_000_000_000_000_000) == nil)
        #expect(StructuredField.integer(.min) == nil)
        for (value, expected) in [
            (12.0, "12.0"), (1.25, "1.25"), (0.0005, "0.0"), (-0.0001, "0.0"),
            (1.2345, "1.234"), (1.2355, "1.236"), (-0.0015, "-0.002"),
            (999_999_999_999.9994, "999999999999.999"),
        ] {
            #expect(StructuredField.decimal(value) == expected)
        }
        for overflow in [999_999_999_999.9995, -1e12, .infinity, .nan] {
            #expect(StructuredField.decimal(overflow) == nil)
        }
    }
}
