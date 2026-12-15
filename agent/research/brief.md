# Swift browser research brief

Decide how to bootstrap a native engine from standards and verify independent rendering of https://helgesver.re/ against Chrome on macOS.

1. Which machine-readable definitions are suitable for deterministic Swift generation?
2. Where should DOM, scripts, layout and device rendering exchange data?
3. What evidence establishes conformance and pixel parity? What can drift?
4. Which platform facilities are necessary and which algorithms belong in Swift?

| System | Entry | Focus |
|---|---|---|
| Ladybird | https://github.com/LadybirdBrowser/ladybird | code generators |
| Webref | https://github.com/w3c/webref | CSS and IDL |
| HTML | https://html.spec.whatwg.org/ | parsing and entities |
| ECMAScript | https://tc39.es/ecma262/ | evaluation and Test262 |
| WPT | https://web-platform-tests.org/ | conformance |
| Metal | https://developer.apple.com/metal/ | compositing and fonts |
| Chrome | https://helgesver.re/ | observable target |

Prioritize data models, terminology, workflows, integration, then limitations. Each report covers overview, glossary, entity relationships and workflow diagrams, strengths, gaps and linked primary sources. Mark every section 🟢 verified, 🟡 inferred or 🔴 unknown. Link claims to evidence.

## Follow-up prototypes

Measure independent layout models using the same questions and evidence standards above.
* [CSS Grid](https://www.w3.org/TR/css-grid-2/), [Flexbox](https://www.w3.org/TR/css-flexbox-1/) and [tables](https://www.w3.org/TR/CSS22/tables.html) need separate track assignment strategies.
* [CSS Fonts](https://www.w3.org/TR/css-fonts-4/) and [CSS Text](https://www.w3.org/TR/css-text-3/) determine line geometry.
* [CSS Values](https://www.w3.org/TR/css-values-4/) determines computed lengths and colors.
