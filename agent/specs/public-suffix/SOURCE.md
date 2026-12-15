# Public Suffix List source

`public_suffix_list.dat` was downloaded on 2026-12-15 from the official
Public Suffix List distribution. Its content digest pins the snapshot.

Source URL

`https://publicsuffix.org/list/public_suffix_list.dat`

SHA-256

`be3c5efd9195a1085de3e1520363d0bce8908752a69790d561fd90a7833f78c6`

Regenerate the runtime table from the repository root.

```sh
swift agent/specs/public-suffix/generate.swift \
  --input agent/specs/public-suffix/public_suffix_list.dat \
  --output Sources/Networking/PublicSuffixRules.generated.swift

swift agent/specs/public-suffix/generate.swift \
  --input agent/specs/public-suffix/public_suffix_list.dat \
  --output Sources/Networking/PublicSuffixRules.generated.swift --check
```
