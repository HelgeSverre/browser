# Focused cascade-layer reference inputs

- Upstream: `css/css-cascade/layer-basic.html`, `layer-important.html`, and
  `layer-vs-inline-style.html` from web-platform-tests/wpt
- Revision: `67800dc28b488f37022d30fcc34dec51121f2398`
- Retrieved: 2026-12-15
- License: BSD 3-Clause, retained in `LICENSE.md`

The focused Swift regression covers pre-declared named order, nested normal and
important layers, unlayered important declarations, and inline important
precedence.

An independent Swift probe read the stylesheet and inline declaration data
from the three HTML inputs, applied the same class and ID attributes to local
nodes, and checked the expected green foreground or background. It matched
68/68 basic, 18/18 important and 4/4 inline results. This measures the CSS
cascade independently of the JavaScript test harness.

The implementation still lacks `@import` layer assignment, `revert-layer`,
CSSOM mutation and layer ordering across shadow-tree contexts.
