# Focused selector-list reference input

- Upstream: `css/selectors/is-where-not.html` from web-platform-tests/wpt
- Revision: `67800dc28b488f37022d30fcc34dec51121f2398`
- Retrieved: 2026-12-15
- License: BSD 3-Clause, retained in `LICENSE.md`

The pinned input exercises complex selector lists nested in `:is()`, `:where()`,
and `:not()`. The Swift behavioral tests cover representative list matching,
forgiving parsing for `:is()` and `:where()`, unforgiving parsing for `:not()`,
and Selectors 4 specificity.

Not covered by this focused implementation: namespaces, pseudo-elements,
relative-selector lists, and `:has()`.
