# File views

One native view for every folder: on this Mac, over SFTP and over FTP. The owner approved this design on 2026-12-26. [#2073](https://github.com/HelgeSverre/browser/issues/2073) tracks the work.

## Take over the work

1. Read this file and look through [screens](screens).
2. Open [#2073](https://github.com/HelgeSverre/browser/issues/2073). Its table gives the order. The [board](../../board.md) says which parts are taken, and the last comment in each issue says what is done and what is next.
3. Take the first part that is **Ready**. Its issue has the scope and the acceptance checks.
4. When a decision changes, change it here in the same pull request.

## Files here

| File | Content |
| --- | --- |
| `screens/*.png` | Every board as a picture |
| `Files.dc.html` | The view itself, in all its states. The colors, sizes and texts are in here. |
| `Main.dc.html`, `Files*.dc.html` | One state of `Files.dc.html` each, chosen with `view` and `theme` |
| `FilesActions.dc.html`, `FilesModel.dc.html`, `FilesParts.dc.html` | Actions by place, the data model, and icons, rows, marks and keys |
| `canvas.json` | Names and places of the boards on the design canvas |
| `render.js` | Draws the pictures again after a change: `node agent/design/file-views/render.js FilesMenu` |

These files are the design that counts. The owner also has them on a private canvas.

| Screen | Shows | Issue |
| --- | --- | --- |
| [Files](screens/Files.png), [Main](screens/Main.png) | A folder in dark and light | [#2077](https://github.com/HelgeSverre/browser/issues/2077) |
| [FilesSelected](screens/FilesSelected.png), [FilesDetails](screens/FilesDetails.png) | Actions for a selection, and the details panel | [#2077](https://github.com/HelgeSverre/browser/issues/2077) |
| [FilesMenu](screens/FilesMenu.png), [FilesFolderMenu](screens/FilesFolderMenu.png) | The menus of an item and of the folder | [#2077](https://github.com/HelgeSverre/browser/issues/2077), [#2078](https://github.com/HelgeSverre/browser/issues/2078) |
| [FilesServer](screens/FilesServer.png) | SFTP, where rights are unknown | [#2077](https://github.com/HelgeSverre/browser/issues/2077) |
| [FilesAccount](screens/FilesAccount.png), [FilesAccountMenu](screens/FilesAccountMenu.png), [FilesReadOnly](screens/FilesReadOnly.png) | FTP servers that report rights | [#2077](https://github.com/HelgeSverre/browser/issues/2077), [#2079](https://github.com/HelgeSverre/browser/issues/2079) |
| [FilesEmpty](screens/FilesEmpty.png), [FilesPrivate](screens/FilesPrivate.png), [FilesRefused](screens/FilesRefused.png), [FilesLost](screens/FilesLost.png) | Nothing to show, and why | [#2077](https://github.com/HelgeSverre/browser/issues/2077) |
| [FilesRename](screens/FilesRename.png), [FilesMove](screens/FilesMove.png), [FilesConflict](screens/FilesConflict.png) | Changes, and a name that is taken | [#2078](https://github.com/HelgeSverre/browser/issues/2078) |
| [FilesDelete](screens/FilesDelete.png) | The question before a server deletes | [#2079](https://github.com/HelgeSverre/browser/issues/2079) |
| [FilesDrop](screens/FilesDrop.png), [FilesUpload](screens/FilesUpload.png) | Upload by dropping, and its progress | [#2080](https://github.com/HelgeSverre/browser/issues/2080) |
| [FilesSearch](screens/FilesSearch.png), [FilesSearchServer](screens/FilesSearchServer.png) | Search on this Mac and on a server | [#2081](https://github.com/HelgeSverre/browser/issues/2081) |

## What each place can do

"If offered" is known after the login. FTP lists its extensions in the reply to `FEAT`, and SFTP in its version reply.

| Action | This Mac | SFTP | FTP and FTPS |
| --- | --- | --- | --- |
| List a folder | Yes | Yes | Yes, with exact facts if `MLSD` is offered |
| Know what the account may do | Yes, macOS says | Never reported | If `MLSD` has the `perm` fact |
| Owner and mode | Yes | Yes | If listed |
| Free space | Yes | If `statvfs@openssh.com` is offered | If `AVBL` is offered |
| See changes by others | At once | On reload | On reload |
| Upload, download | A copy | Yes | `STOR`, `RETR` |
| Resume | Not needed | By offset | If `REST STREAM` is offered |
| Keep the date of a file | Yes | `SETSTAT` | If `MFMT` is offered |
| New folder | Yes | `MKDIR` | `MKD` |
| Rename and move | Yes | `RENAME`, on one server | `RNFR` and `RNTO`, on one server |
| Duplicate | Yes | If `copy-data` is offered, else down and up | Down and up |
| Trash with undo | Yes | No | No |
| Delete for good | Only on a disk without a Trash | `REMOVE`, `RMDIR` | `DELE`, `RMD` |
| Change permissions | Yes | `SETSTAT` | If `SITE CHMOD` is offered |
| Finder, Terminal, Open With, Quick Look | Yes | After a download | After a download |

## Data model

Every place fills in the same values. The view reads them and never asks for the protocol.

| Type | Content | Added by |
| --- | --- | --- |
| [`FileListing`](../../../Sources/Networking/FileListing.swift) | The entries of one folder and the access to the folder itself | [#2074](https://github.com/HelgeSverre/browser/issues/2074) |
| `FileListing.Entry` | Name in bytes, kind, link target, size, times, mode, owner, group, identity, access | [#2074](https://github.com/HelgeSverre/browser/issues/2074) |
| `FileTime` | An instant, exact to the second, or the server's words when the time zone is unknown | [#2074](https://github.com/HelgeSverre/browser/issues/2074) |
| [`FileAccess`](../../../Sources/Networking/FileAccess.swift) | The allowed and the refused actions. An action in neither is unknown. | [#2074](https://github.com/HelgeSverre/browser/issues/2074) |
| `FilePlace` | A disk (read only, has a Trash) or a server and account, the actions it has at all, and whether it is encrypted | [#2075](https://github.com/HelgeSverre/browser/issues/2075), [#2076](https://github.com/HelgeSverre/browser/issues/2076) |
| Free space, time of reading, who refused | More of `FileListing` and `FileAccess` | [#2075](https://github.com/HelgeSverre/browser/issues/2075) |
| `FileChange` | Make folder, rename, move, copy, trash, delete or upload, as a value that can wait, run again and be undone | [#2078](https://github.com/HelgeSverre/browser/issues/2078) |

The first rule that applies gives the verdict on an action:

1. The place has no such command: **not possible here**.
2. The server refused it in this folder during this login: **refused**, with its words.
3. The place reports access, as macOS always does and FTP does with `perm`: **allowed** or **refused**.
4. Nothing is known: **unknown**.

| Verdict | Menus | Bottom bar | Details panel |
| --- | --- | --- | --- |
| Allowed | Shown | Shown | Check mark |
| Unknown | Shown, and the server decides | Shown | Question mark |
| Refused | Greyed out | Hidden | Cross |
| Not possible here | Hidden | Hidden | Hidden |

Mode and owner are shown but never decide, because the groups of the account are not known. `perm` is "a guide only" (RFC 3659 §7.5.5), so the reply to a command wins over it.

## Decisions

- **No new toolbar buttons.** Actions are in the bottom bar when something is selected, in menus and on keys.
- **The address stays.** The tab shows the native view in place of the page, as it does for [internal pages](../../../Sources/Browser/Pages/InternalPageView.swift), so history, bookmarks and restored tabs need nothing new.
- **Deleting.** This Mac moves to the Trash and offers Undo. A server has no Trash, so the view asks first.
- **Nothing is replaced without a question.** RFC 959 lets a server replace a file on rename without a word, so look before renaming.
- **One kept connection** per server and account runs one command at a time. A change is never sent twice, because the first may have worked.
- **Duplicate has no key**, because Command–D adds a bookmark.
- **Web pages** may link to a folder on a server. Nothing in a page can start, answer or read a change.
- **Link targets over SFTP** take a request for each link, so a listing has none. The details panel can ask when it shows one link.
