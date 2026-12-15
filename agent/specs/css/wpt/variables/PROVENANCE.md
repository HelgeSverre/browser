# CSS custom property WPT evidence

Pinned from web-platform-tests commit
`67800dc28b488f37022d30fcc34dec51121f2398`.

| File | Upstream path | Behavior covered |
| --- | --- | --- |
| `css-vars-custom-property-case-sensitive-001.html` | `css/css-variables/css-vars-custom-property-case-sensitive-001.html` | Custom-property identifiers preserve case. |
| `custom-properties-inherit.html` | `css/css-variables/custom-properties-inherit.html` | Custom properties inherit and descendants can override them. |

The [cycle diagrams](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/css/css-variables/variable-cycles.html) are also pinned here. A Swift probe evaluated their eleven sets of declarations through the stylesheet API and checked which properties computed to invalid values. All eleven matched across twenty runs each. This is a data check, independent of the upstream JavaScript harness.

The [current CSS Variables draft](https://drafts.csswg.org/css-variables/#cycles) and [CSSWG resolution](https://github.com/w3c/csswg-drafts/issues/11500) distinguish a selected fallback from one skipped because the primary value is valid. The tests exercise both cases.

Supported behavior includes per-element cycle invalidation, nested fallbacks,
case-sensitive names, inherited computed tokens, and bounded substitution.
Unsupported CSS Variables features include registered properties and animation
semantics.
