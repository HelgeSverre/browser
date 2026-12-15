# Ladybird research report

## Overview 🟢

[Ladybird](https://github.com/LadybirdBrowser/ladybird) is an independent browser
engine with a C++ core. Its decomposition is instructive even though this project
will use Swift. `LibWeb` owns HTML, CSS, DOM, events, layout and web APIs;
`LibJS` owns JavaScript; platform code supplies UI and helper processes. Its
[architecture documentation](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/ProcessArchitecture.md)
places image decoding and network connections out of the renderer process.

The transferable lesson is spec-shaped subsystem boundaries, not its C++ API,
graphics stack, or third-party choices. Ladybird itself uses external libraries,
so it is not a direct implementation model for the “Swift except platform
facilities” constraint.

## Glossary 🟢

| Ladybird term | General concept | Implication for Helge Browser |
| --- | --- | --- |
| LibJS | ECMAScript parser, runtime and collector | A standalone `HelgeJS` target, with Web API calls represented by explicit host bindings |
| LibWeb | document, CSS, layout and web-platform algorithms | Separate Swift modules for DOM, HTML, CSS and Layout |
| WebIDL bindings | Web-facing interface adapters | Generate Swift declarations and binding thunks, leaving algorithm bodies handwritten |
| StyleProperties | computed CSS values indexed by a generated property identifier | Generate an immutable property ID table and typed metadata |
| layout tree | boxes created from DOM and computed style | A value-oriented layout snapshot that no JavaScript runtime object owns |
| paint tree / stacking contexts | draw order and hit-test representation | A renderer-neutral display list submitted to Metal |

## Data model and code generation 🟢

Ladybird uses WebIDL files to generate binding code. Its [IDL addition guide](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/AddNewIDLFile.md)
shows one source interface producing generated wrappers, while implementations
remain explicit. It also maintains CSS JSON registries that generate property
IDs, style accessors, parsing metadata and WebIDL surface. The
[CSS generated-file guide](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/CSSGeneratedFiles.md)
documents `Properties.json`, keywords, units, pseudo classes and descriptors.

Recommended Swift equivalent:

```text
WebIDL / W3C-WHATWG data / curated CSS metadata
              |
        generator executable
              |
GeneratedSources/ (checked in, reproducible)
  - DOM interface protocols and descriptors
  - property, keyword, unit and pseudo-class enums
  - immutable CSS metadata tables
  - JS-to-host conversion and exposure declarations
              |
handwritten implementations in HelgeDOM, HelgeCSS, HelgeJS
```

Keep source provenance, spec anchor and generator version with every generated
record. Do not generate the normative algorithms. That preserves auditability
when a standard’s prose changes and keeps generated output compact.

## Load-to-paint workflow 🟢

Ladybird’s [load-to-paint guide](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/LibWebFromLoadingToPainting.md)
documents this useful execution sequence:

```text
URL loader -> decoded byte stream -> HTML tokenizer/tree builder -> DOM
                                     ^                        |
                                     |                  parser-blocking JS
                                     |                        |
CSS parser -> stylesheet/CSSOM -> cascade/computed style -> box tree
                                                          -> formatting contexts
                                                          -> paint tree / stacking contexts
                                                          -> display commands -> GPU
```

The HTML parser and JavaScript must be allowed to re-enter each other for
scripts and `document.write`. The DOM and JS realm should therefore be isolated
by host-binding protocols and scheduling APIs. Layout must consume an
immutable document-and-style snapshot so it can be retried after mutation and
rendered without direct access to JS heap values.

## Test approach 🟢

Ladybird classifies web tests as text, layout, reference and screenshot tests,
and runs WPT separately. Its [testing guide](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/Testing.md)
also keeps JS runtime, AST and bytecode snapshots distinct. That supports this
project’s first milestone well:

1. Fast unit suites for byte decoding, tokenizer states, DOM mutation,
   selectors, CSS value parsing, layout geometry, display-list ordering and
   JavaScript semantics.
2. Test262 subsets for `HelgeJS`, expanded only through recorded upstream
   revisions.
3. Imported WPT subsets by feature, producing machine-readable expected-pass
   manifests.
4. Deterministic screenshot and DOM/layout-dump tests using a fixed viewport,
   scale, color space, font set, clock and network fixture archive.
5. A Chrome baseline capture for helgesver.re, plus an alpha-diff metric that
   reports differing pixels, maximum channel delta and diff artifact. It
   should explicitly fail if the target cannot be captured from its archived
   response graph.

## Strengths and limitations 🟢

Strengths include specification-aligned vocabulary, mature separation of JS,
web platform and platform ports, and data-driven CSS metadata. Their
documentation also treats screenshots as a first-class test type. Limitations
for this project are equally useful. Their load-to-paint document says it is a
work in progress, their engine has broad existing compatibility obligations,
and their renderer interfaces target different platform assumptions.

For the initial milestone, adopt the decomposition and generator discipline,
but constrain scope to the observed helgesver.re resource graph. Treat pixel
parity as reproducibility against a fixed Chrome build and captured inputs.
Live-site parity is a moving target because the site, Chrome, system fonts and
network resources can change.

## Sources

- [Ladybird repository](https://github.com/LadybirdBrowser/ladybird)
- [Library documentation index](https://github.com/LadybirdBrowser/ladybird/tree/master/Documentation)
- [From loading to painting](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/LibWebFromLoadingToPainting.md)
- [CSS generated files](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/CSSGeneratedFiles.md)
- [Adding an IDL file](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/AddNewIDLFile.md)
- [Testing](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/Testing.md)
- [Process architecture](https://github.com/LadybirdBrowser/ladybird/blob/master/Documentation/ProcessArchitecture.md)
