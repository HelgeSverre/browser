# Media query WPT evidence

Pinned from the web-platform-tests repository at commit
`67800dc28b488f37022d30fcc34dec51121f2398`.

## Supported evidence

| File | Upstream source | Coverage | Status |
| --- | --- | --- | --- |
| `mq-range-001.html` | `css/mediaqueries/mq-range-001.html` | A range expression without an operator invalidates its query. | Supported |

The implementation additionally supports viewport-width comparisons, legacy
`min-width` and `max-width`, chained width ranges, `px`, `em`, `rem`,
comma alternatives, and `and`, `not`, and `only`.

## Unsupported cases

Unsupported media features and units evaluate to false. Generalized `or`
conditions remain unsupported because the pinned WPT evidence requires an
invalid range expression joined with `or` to leave the rule unapplied.
