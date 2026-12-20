# Encoding indexes

[WHATWG Encoding at 2e7ee1f8](https://github.com/whatwg/encoding/tree/2e7ee1f8bbbb92f5d35a932e72fb01f8e1bc84ca)
supplies indexes.json, encodings.json and LICENSE unchanged. SpecGen checks
the two data files and emits the multibyte labels, scalar indexes and GB18030
ranges used by the web codecs. The generated source incorporates the tables
under the BSD 3-Clause terms in LICENSE.

To refresh, copy all three files from one upstream revision, update the pin
and SHA-256 values in SpecGen, then run `swift run SpecGen` and review the diff.
