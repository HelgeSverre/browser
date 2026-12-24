import DOM
import Testing

@testable import CSS

/// CSS Cascade 5 §6.1 and §6.5 for the user origin, and the index of selectors that hide everywhere.
@Suite("User styles")
struct UserStylesTests {
    private func sheet(
        _ author: String = "",
        userAgent: String = "",
        everywhere: [String] = [],
        excluding: Set<String> = [],
        hidden: [String] = [],
        styles: [(selector: String, declarations: String)] = []
    ) -> StyleSheet {
        StyleSheet(
            authorSheets: [StyleSheet.parseAuthorSheet(author, viewportWidth: 320)],
            userAgent: userAgent,
            user: UserStyles(
                index: HidingIndex(everywhere),
                excluding: excluding,
                hidden: hidden,
                styles: styles
            ),
            viewportWidth: 320
        )
    }

    private func element(_ tag: String = "div", _ attributes: [String: String] = [:]) -> Node {
        Node(tag: tag, attributes: attributes)
    }

    @Test(arguments: [
        ".promo { display: block !important }",
        "@layer a { .promo { display: block !important } }",
        "div.promo { all: initial !important }",
        ".promo { display: revert !important }",
    ])
    func noAuthorRuleShowsAHiddenElement(author: String) {
        let node = element("div", ["class": "a promo", "style": "display: flex !important"])
        #expect(sheet(author, everywhere: [".promo"]).style(for: node)["display"] == "none")
        #expect(sheet(author, hidden: [".promo"]).style(for: node)["display"] == "none")
        #expect(sheet(author).style(for: node)["display"] != "none")
    }

    @Test func anAnimationCannotShowAHiddenElement() {
        let css = """
            @keyframes show { from, to { display: block } }
            .promo { animation: show 1s infinite }
            """
        let node = element("div", ["class": "promo"])
        for sheet in [sheet(css, everywhere: [".promo"]), sheet(css, hidden: [".promo"])] {
            let style = sheet.style(for: node)
            let effects = sheet.cssAnimations(for: node, style: style)
            #expect(style["display"] == "none")
            #expect(effects.rules.isEmpty || effects.importantProperties.contains("display"))
        }
    }

    /// Normal user declarations rank above the browser's and below the page's.
    @Test func normalUserStylesYieldToThePage() {
        let styles = [(selector: "p", declarations: "color: red; margin-top: 3px")]
        let node = element("p")
        let plain = sheet(userAgent: "p { color: gray }", styles: styles).style(for: node)
        #expect(plain["color"] == "red")
        #expect(plain["margin-top"] == "3px")
        let authored = sheet("p { color: blue }", userAgent: "p { color: gray }", styles: styles)
        #expect(authored.style(for: node)["color"] == "blue")
        let reverted = sheet("p { color: revert }", userAgent: "p { color: gray }", styles: styles)
        #expect(reverted.style(for: node)["color"] == "red")
        let twice = sheet(
            "p { color: revert }",
            userAgent: "p { color: gray }",
            styles: [(selector: "p", declarations: "color: revert")]
        )
        #expect(twice.style(for: node)["color"] == "gray")
    }

    @Test func importantUserStylesBeatThePage() {
        let styled = sheet(
            "p { height: 9px !important }",
            styles: [(selector: "p", declarations: "height: 0 !important")]
        )
        #expect(styled.style(for: element("p", ["style": "height: 8px !important"]))["height"] == "0")
    }

    @Test func theIndexFindsASelectorByItsLastCompound() {
        let list = element("div", ["id": "list"])
        let item = element("p", ["title": "x"])
        list.append(item)
        let sheet = sheet(everywhere: ["#list > p", "[title=\"y\"]", ".none + p"])
        #expect(sheet.style(for: item)["display"] == "none")
        #expect(sheet.style(for: list)["display"] == nil)
        _ = item.setAttribute("title", value: "y")
        _ = list.removeAttribute("id")
        #expect(sheet.style(for: item)["display"] == "none")
    }

    @Test func aPageCanExcludeSelectorsOfTheIndex() {
        let names = [".one", "#two", "p.three"]
        let nodes = [
            element("div", ["class": "one"]), element("div", ["id": "two"]), element("p", ["class": "three"]),
        ]
        for (name, node) in zip(names, nodes) {
            #expect(sheet(everywhere: names).style(for: node)["display"] == "none")
            #expect(sheet(everywhere: names, excluding: [name]).style(for: node)["display"] == nil)
        }
        #expect(
            sheet(everywhere: names, excluding: [".one"]).style(for: nodes[1])["display"] == "none"
        )
    }

    /// Lists aim one name at small elements. A page that puts it on the root would vanish.
    @Test func oneNameNeverHidesTheWholePage() {
        for tag in ["html", "body"] {
            let node = element(tag, ["class": "promo", "id": "promo"])
            #expect(sheet(everywhere: [".promo", "#promo"]).style(for: node)["display"] == nil)
            #expect(sheet(hidden: [".promo"]).style(for: node)["display"] == "none")
        }
    }

    @Test func anInvalidSelectorDropsOnlyItself() {
        let selectors = [".1st", "p:unknown(", "p }", ".ok"]
        let node = element("p", ["class": "ok"])
        let other = element("p", ["class": "1st"])
        for sheet in [sheet(everywhere: selectors), sheet(hidden: selectors)] {
            #expect(sheet.style(for: node)["display"] == "none")
            #expect(sheet.style(for: other)["display"] == nil)
        }
    }

    /// Layout reuses a sibling's style when the same rules match.
    @Test func hiddenAndVisibleSiblingsDoNotShareAStyle() {
        let sheet = sheet("p { color: red }", everywhere: [".promo"])
        let visible = sheet.match(element("p", ["class": "text"]))
        let hidden = sheet.match(element("p", ["class": "promo"]))
        #expect(!hidden.matchesSameRules(as: visible))
        #expect(hidden.matchesSameRules(as: sheet.match(element("p", ["class": "promo"]))))
        #expect(!sheet.match(element("div", ["class": "promo"])).isEmpty)
    }

    /// Layout asks for these to know which changes need new styles.
    @Test func theSheetReportsWhatTheIndexDependsOn() {
        let sheet = sheet(everywhere: ["[data-slot]", "p:hover > a", ".promo"])
        #expect(sheet.attributeSelectorNames == ["data-slot"])
        #expect(sheet.userActions == .hover)

        let paragraph = element("p")
        let link = element("a")
        paragraph.append(link)
        var matcher = sheet.userActionMatcher(in: paragraph)
        paragraph.userActionState.insert(.hover)
        #expect(matcher.changedElements(for: .hover).count == 1)
    }

    @Test func generatedBoxesHideOnTheirOwn() {
        let node = element("p", ["class": "a"])
        let sheet = sheet("p::before { content: 'x' }", everywhere: ["p.a::before"])
        #expect(sheet.style(for: node)["display"] == nil)
        let before = sheet.style(for: sheet.match(node, pseudoElement: "before"), inheriting: [:])
        #expect(before["display"] == "none")
    }
}
