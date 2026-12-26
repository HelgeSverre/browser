# FTP and SFTP support

Reviewed on 2026-12-26. The browser reads files and directories. It does not write to a server yet. The approved design for a native file view, which adds that, is in [file-views](../design/file-views/README.md).

| Scheme | Protocol | Port | Encryption |
| --- | --- | --- | --- |
| `ftp` | FTP, RFC 959 | 21 | None |
| `ftpes` | FTP with explicit TLS, RFC 4217 | 21 | TLS after `AUTH TLS`, before the login |
| `ftps` | FTP with implicit TLS | 990 | TLS from the first byte |
| `sftp` | SFTP version 3 over SSH, RFC 4251 to 4254 | 22 | SSH |

RFC 1738 defines only the `ftp` address. `ftpes` and `ftps` follow common FTP clients. An FTP path starts in the login directory, and `%2F` at its start makes it absolute. An SFTP path is absolute, and an empty one means the login directory.

## Decisions

| Topic | Decision |
| --- | --- |
| Transport | One `URLProtocol` for all four, so downloads, cancellation and the network log work as for HTTP |
| Data connections | Passive only: `EPSV`, then `PASV`. The host that `PASV` names is ignored, because it is often wrong behind a router. |
| Directories | `MLSD` if the server offers it, else `LIST` in the forms of `ls -l` and `dir` |
| Rights | Allowed or refused only when FTP sends the `perm` fact. Otherwise unknown: SFTP never says, and the mode does not tell which groups the account is in. |
| Explicit TLS | A framer below TLS sends `AUTH TLS`, because Network framework cannot add TLS to an open connection |
| SSH algorithms | `curve25519-sha256` with AES-GCM, which CryptoKit offers and current servers accept |
| SSH login | `password`, else `keyboard-interactive` with the password as every answer |
| File types | Images by their first bytes, HTML and SVG by name, text by its content. The rest is saved. |
| Documents | No scripts, origin or requests, as for Gopher |

## Logins

The login comes from the address, then from this launch, then from the saved ones. FTP tries `anonymous` last. If none works, a sheet asks. The login never appears in the address field after loading, the history or the network log.

`CredentialStoreBackend` stands between the browser and saved credentials, and `UserProfile.credentials` is the only place that picks one. `UnsecureCredentialStoreBackend` writes logins and Gemini identities to the profile's `credentials.json` as **plain text, on purpose**, to make debugging easy. A passkey would be one more property of `Credentials`.

[#1597](https://github.com/HelgeSverre/browser/issues/1597) replaces that backend. It also covers two checks that are missing on purpose until then: every FTPS certificate and every SSH host key is accepted.

## Links in other applications

The app bundle declares all four schemes. macOS sends a link here at once if no other application claims its scheme. For the rest, such as `ftp`, the user chooses **Set as Default…** under **Settings → Advanced**, which asks for each scheme that does not open here yet.

## Left out

- Uploading, renaming and deleting, until [#2079](https://github.com/HelgeSverre/browser/issues/2079) and [#2080](https://github.com/HelgeSverre/browser/issues/2080).
- SSH keys and agents, and servers without AES-GCM or Curve25519.
- Active mode, and FTP servers that insist on resuming the control connection's TLS session for data.
