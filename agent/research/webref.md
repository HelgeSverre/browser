# W3C Webref research report

## System overview

🟢 [Webref](https://github.com/w3c/webref) is the W3C-maintained collection of
machine-readable extracts from browser specifications. Reffy produces the
extracts. `main` contains raw data and `curated` applies reviewed patches;
Webref explicitly recommends curated data for consumers that cannot tolerate
invalid or inconsistent extracts. The pinned bootstrap input and checksums are
in [`../specs/webref/PROVENANCE.md`](../specs/webref/PROVENANCE.md).

This is source material for generated declarations and registries. It cannot
substitute for normative algorithms in [DOM](https://dom.spec.whatwg.org/),
[HTML](https://html.spec.whatwg.org/multipage/),
[CSS Syntax](https://drafts.csswg.org/css-syntax-3/), or [Web IDL](https://webidl.spec.whatwg.org/).

## Glossary

🟢 **Web IDL** is the interface description language used by web
specifications. Interfaces, dictionaries, enums, callbacks, mixins and
extended attributes describe exposed surface area.

🟢 **IDL index** is one Web IDL extraction for a specification series. It
includes partial interfaces and mixins, so it is an input to linking rather
than a ready Swift module.

🟢 **CSS feature** is a property, descriptor, value, selector, function, or
at-rule record. The consolidated `css.json` also carries syntax, definitions,
extensions, aliases, and CSSOM declaration spellings.

🟢 **Element extract** maps markup names to their implementing interface and
source definition. It is useful for a parser and element factory registry.

## Data model

🟢 The local snapshot has 842 properties, 174 functions, 537 value types, 162
selectors and 55 at-rules. Each CSS entry has a stable name plus source URL;
some include `syntax`, `legacyAliasOf`, `styleDeclaration`, `longhands`,
`resetLonghands`, or `extended` metadata.

```mermaid
erDiagram
  Spec ||--o{ IDLDefinition : extracts
  Spec ||--o{ CSSFeature : defines_or_extends
  Spec ||--o{ Element : defines
  IDLDefinition ||--o{ IDLMember : contains
  Element }o--|| IDLDefinition : implements
  CSSFeature }o--o{ CSSFeature : references
```

🟡 Proposed generator data flow:

```mermaid
flowchart LR
  I[versioned Webref files] --> V[validate schema and checksums]
  V --> N[normalize names and references]
  N --> S[Swift source generator]
  S --> R[generated registries and value types]
  R --> T[fixture and conformance tests]
```

The generator should model IDL nullability, sequences, union types,
dictionaries, inheritance, partial interfaces, includes statements and
extended attributes as explicit syntax-tree cases. It should generate internal
registries plus a deliberately selected public API. Directly mapping the full
Web IDL surface into public Swift protocols would freeze an implementation
before DOM behavior exists.

For CSS, generate canonical property identifiers, aliases and metadata tables.
Keep the grammar strings as input to a hand-built CSS parser. A Swift enum of
all property names is appropriate. A Swift enum of every legal CSS value is
not, because CSS grammar composes values and evolves independently.

## Workflows

🟢 Snapshot refresh follows this sequence.

1. Resolve and record an immutable curated commit.
2. Download the selected files and license.
3. Verify SHA-256 and JSON syntax in CI.
4. Run the generator in a deterministic locale and compare generated output.
5. Compile and run parser and registry tests.
6. Review the input and generated-source diff in a pull request.

🟢 Runtime flow should retain a clean boundary.

```mermaid
flowchart LR
  H[HTML tokenizer and tree builder] --> D[DOM model]
  C[CSS tokenizer and cascade] --> S[computed style]
  D --> L[layout tree]
  S --> L
  L --> P[display list]
  P --> M[Metal renderer]
  J[JavaScript VM] <--> D
```

Webref participates at build time only. It does not enter the render loop or
the JavaScript VM.

## Strengths and limitations

🟢 Strengths are an MIT license, reproducible snapshots, source links,
curated validity guarantees for Web IDL, and structured CSS metadata. It is a
well suited bootstrap input for property lookup and declaration tables.

🟡 A single `html.idl` describes exposed APIs but does not encode the HTML
tokenizer state machine, tree-construction insertion modes, custom-element
reaction algorithms, rendering behavior, or DOM mutation algorithms. Those
must be implemented from their normative algorithms and tested independently.

🟡 CSS `syntax` strings define grammar but resolution still needs tokens,
variables, cascading, inheritance, specified and computed values, used values,
and layout. Support should initially be gated by rendering tests for the target
page rather than claiming support based on a generated identifier.

🔴 It remains unknown which curated revision will be compatible with an
eventual Swift Web IDL parser until that parser and its corpus are implemented.
The generator should fail with a diagnostic for unsupported IDL constructs.

## Sources

- [Webref README and curation guarantees](https://github.com/w3c/webref/tree/a47e64b51954f72c781776e8bd34216540e50835)
- [Curated Webref CSS source](https://github.com/w3c/webref/blob/a47e64b51954f72c781776e8bd34216540e50835/ed/css.json)
- [Curated Webref DOM IDL](https://github.com/w3c/webref/blob/a47e64b51954f72c781776e8bd34216540e50835/ed/idl/dom.idl)
- [Curated Webref HTML IDL](https://github.com/w3c/webref/blob/a47e64b51954f72c781776e8bd34216540e50835/ed/idl/html.idl)
- [Webref license](https://github.com/w3c/webref/blob/678e4c5aadf1964c9e0810483e198b236394e4c6/LICENSE)
