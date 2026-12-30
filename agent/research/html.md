# HTML Standard research report

## Overview 🟢

The [HTML Living Standard](https://html.spec.whatwg.org/multipage/) defines the
HTML syntax, tree construction, document APIs, navigation, loading and many
browser behaviors. It delegates core tree concepts to [DOM](https://dom.spec.whatwg.org/),
URL handling to [URL](https://url.spec.whatwg.org/), and byte decoding to
[Encoding](https://encoding.spec.whatwg.org/). The initial engine should treat
HTML parsing as a deterministic, separately testable input-to-DOM subsystem.

## Glossary 🟢

| Standard term | Engine model | Meaning |
| --- | --- | --- |
| tokenization | `HTMLTokenizer` | Converts decoded code points to tokens while retaining tokenizer state. |
| tree construction | `HTMLTreeBuilder` | Consumes tokens to construct and repair a DOM tree. |
| insertion mode | `InsertionMode` | Tree-builder state governing context-sensitive token handling. |
| stack of open elements | `OpenElementStack` | Ordered element stack used by tree construction. |
| active formatting elements | `ActiveFormattingElements` | Reconstruction state for misnested formatting content. |
| named character reference | generated lookup table | Named `&...;` source mapping to one or two Unicode scalar values. |

## Data model 🟢

The parsing section explicitly separates input bytes, character encoding
selection, preprocessing, tokenization and tree construction.
[The parsing overview](https://html.spec.whatwg.org/multipage/parsing.html#overview-of-the-parsing-model)
and [tokenizer states](https://html.spec.whatwg.org/multipage/parsing.html#tokenization)
make this a strong module boundary.

```mermaid
flowchart LR
  bytes[Network bytes] --> decode[Encoding decoder]
  decode --> preprocess[Input stream preprocessing]
  preprocess --> tokenizer[HTMLTokenizer]
  tokenizer --> tokens[HTMLToken]
  tokens --> builder[HTMLTreeBuilder]
  builder --> dom[DOM Document]
```

Recommended Swift ownership is an immutable `HTMLToken` value type and a
single actor or serial executor owning mutable parser state. The standard
allows parallel algorithms but leaves scheduling to implementations, as
described in [HTML infrastructure](https://html.spec.whatwg.org/multipage/infrastructure.html#parallelism).
The parser itself has ordering-sensitive state and should stay serial.

## Workflows 🟢

### Network document parsing

```mermaid
sequenceDiagram
  participant Loader
  participant Decoder
  participant Tokenizer
  participant Builder
  participant DOM
  Loader->>Decoder: byte chunks and MIME metadata
  Decoder->>Tokenizer: Unicode scalar stream
  Tokenizer->>Builder: start, end, character, comment, doctype tokens
  Builder->>DOM: mutations prescribed by insertion mode
```

The initial implementation should support streaming calls even if its first
network loader buffers content. This preserves correct `script` and encoding
restart architecture.

### HTML without an encoding declaration

Browser uses UTF-8 for both HTTP and local HTML when the BOM, transport
charset, byte prescan and eligible same-origin parent supply no encoding.
[HTML’s encoding sniffing algorithm](https://html.spec.whatwg.org/multipage/parsing.html#determining-the-character-encoding)
leaves this last choice to the implementation. A fixed default keeps modern
UTF-8 documents readable across locales and avoids guessing from the bytes.
Malformed sequences produce U+FFFD. Legacy pages can declare their
encoding to avoid data loss.

This differs from Chrome 159 in our macOS comparison. Chrome decodes
unlabelled bytes `C3 A9` as `Ã©` in windows-1252 while Browser reads `é`.
The WPT `/encoding/sniffing.html` expects windows-1252, so it remains a
known failure under this policy.

### Character reference lookup

The canonical [entities JSON resource](https://html.spec.whatwg.org/entities.json)
maps names to both `codepoints` and `characters`. It contains semicolon and
legacy aliases. Generate a compact Swift trie from the pinned source, then
apply the parser's attribute-context and ambiguous-ampersand rules at runtime.
Never turn every ampersand prefix into a replacement without context.

## Strengths and limitations 🟢

The standard gives executable state-machine behavior, including malformed
markup recovery, which makes example and differential tests meaningful. It is
a Living Standard and its prose remains normative. Generated tables can reduce
transcription errors for stable data such as entities but cannot replace the
tokenization and tree-construction algorithms.

## First-milestone recommendation 🟢

1. Implement UTF-8 decoding, a token model, the data/RCDATA/RAWTEXT/script and
   tag/attribute tokenizer states required by the target page.
2. Implement document, before-html, before-head, in-head, after-head, in-body,
   text, after-body and after-after-body insertion modes with explicit trace
   tests. Expand toward every state before claiming HTML conformance.
3. Generate named-character lookup data from the pinned `entities.json` input
   and test all 2,231 entries as data integrity tests.
4. Use [web-platform-tests](https://github.com/web-platform-tests/wpt/tree/master/html/syntax)
   as the source of parser conformance cases. The full suite is a staged goal.

## Sources

- [HTML parsing](https://html.spec.whatwg.org/multipage/parsing.html)
- [HTML documents and elements](https://html.spec.whatwg.org/multipage/dom.html)
- [HTML entities source](https://html.spec.whatwg.org/entities.json)
- [DOM Standard](https://dom.spec.whatwg.org/)
- [Encoding Standard](https://encoding.spec.whatwg.org/)
- [HTML syntax tests in WPT](https://github.com/web-platform-tests/wpt/tree/master/html/syntax)
