# Webref input provenance

These inputs are an intentionally narrow, reproducible bootstrap set for the
Swift generator. They are data, not an implementation of Web IDL, CSS parsing,
or the DOM algorithms.

| Local file | Upstream immutable URL | SHA-256 |
| --- | --- | --- |
| `css.json` | https://raw.githubusercontent.com/w3c/webref/a47e64b51954f72c781776e8bd34216540e50835/ed/css.json | `4d384be936c37bc8e6cfa5f64f56ca2bf6069eae3c20d559ec91103a31eac859` |
| `dom.idl` | https://raw.githubusercontent.com/w3c/webref/a47e64b51954f72c781776e8bd34216540e50835/ed/idl/dom.idl | `9301a216367ddeb88d8503886a1ab9d6082128c1b24b2f0056bdb7ecc4d15ac2` |
| `html.idl` | https://raw.githubusercontent.com/w3c/webref/a47e64b51954f72c781776e8bd34216540e50835/ed/idl/html.idl | `5c2402ba567043cf86a239166491f8451e9c4a0b33415b022ec4dec1f2271e3d` |
| `html-elements.json` | https://raw.githubusercontent.com/w3c/webref/a47e64b51954f72c781776e8bd34216540e50835/ed/elements/html.json | `56030c8bb725c6009e17ca85ef729aa4cecb9f51926a9ef870f36c5ecb37dfd0` |

The data is from the `curated` branch of [w3c/webref], resolved on 2026-12-15
to `a47e64b51954f72c781776e8bd34216540e50835`. The repository states that
the curated IDL extracts parse and validate, and that the consolidated CSS
file conforms to its schema. Its source repository updates frequently, so
generators must take this directory as an explicit versioned input and never
fetch a moving branch during a build.

`LICENSE` is the Webref MIT license, fetched from the contemporaneous `main`
commit `678e4c5aadf1964c9e0810483e198b236394e4c6`, where repository licensing
metadata resides. Preserve it when redistributing these extracted files.

[w3c/webref]: https://github.com/w3c/webref/tree/a47e64b51954f72c781776e8bd34216540e50835

The Web API inventory pins the [2026-12-18 curated Webref snapshot](https://github.com/w3c/webref/tree/8d48b3927592f2bb829c15092eececff61941e56/ed)
separately from the generator inputs. [api.sha256](api.sha256) records the SHA-256
digests of the original `index.json` and all 353 parsed IDL files it references.
Paths are relative to `ed/`. The inventory verifies the local cache before each run
and downloads missing files only on explicit request.
