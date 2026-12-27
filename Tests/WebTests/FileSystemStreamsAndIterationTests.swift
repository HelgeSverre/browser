import Foundation
import Networking
import Testing

@testable import Web

@Suite("OPFS WritableStream inheritance, directory async iteration, and move()")
struct FileSystemStreamsAndIterationTests {
    private func runPage(_ script: String, origin: String = "https://opfs-\(UUID().uuidString).example.org/")
        async throws -> String
    {
        let page = Page(
            html: """
                <!doctype html><script>
                (async () => {
                  function assert(ok, message) { if (!ok) throw new Error(message || "assertion failed"); }
                  function assertEq(a, b, message) {
                    if (a !== b) throw new Error((message || "mismatch") + ": expected " + JSON.stringify(b) + ", got " + JSON.stringify(a));
                  }
                  async function assertRejects(promise, expectedName, message) {
                    try {
                      await promise;
                    } catch (error) {
                      assertEq(error.name, expectedName, message);
                      return;
                    }
                    throw new Error((message || "expected rejection") + " (" + expectedName + ")");
                  }
                  \(script)
                  document.title = "ok";
                })().catch(error => { document.title = "FAIL:" + (error && error.name ? error.name + ":" + error.message : String(error)); });
                </script>
                """,
            url: URL(string: origin)!
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let deadline = ContinuousClock.now + .seconds(5)
        while page.title.isEmpty && ContinuousClock.now < deadline {
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        return page.title
    }

    @Test(
        "FileSystemWritableFileStream inherits WritableStream, supports getWriter, locked, and pipeTo with atomic staging"
    )
    func writableStreamInheritanceAndPipeTo() async throws {
        let result = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            const file = await root.getFileHandle("streamed.txt", { create: true });
            const writable = await file.createWritable();

            assert(writable instanceof FileSystemWritableFileStream, "instanceof FileSystemWritableFileStream");
            assert(writable instanceof WritableStream, "instanceof WritableStream");
            assertEq(writable.locked, false, "initially unlocked");

            // getWriter locks stream and prevents convenience write/seek/truncate/close
            const writer = writable.getWriter();
            assertEq(writable.locked, true, "locked while writer active");
            await assertRejects(writable.write("x"), "TypeError", "convenience write while locked");
            await assertRejects(writable.seek(0), "TypeError", "convenience seek while locked");
            await assertRejects(writable.truncate(0), "TypeError", "convenience truncate while locked");
            await assertRejects(writable.close(), "TypeError", "close while locked");

            await writer.write("hello ");
            await writer.write(new TextEncoder().encode("world"));
            // Still uncommitted before close
            assertEq(await (await file.getFile()).text(), "", "uncommitted writer writes invisible");
            await writer.close();
            assertEq(await (await file.getFile()).text(), "hello world", "writer close commits");

            // ReadableStream.prototype.pipeTo commits atomically
            const pipedFile = await root.getFileHandle("piped.txt", { create: true });
            const source = new ReadableStream({
              start(controller) {
                controller.enqueue("chunk-1:");
                controller.enqueue(new TextEncoder().encode("chunk-2"));
                controller.close();
              }
            });
            const pipeTarget = await pipedFile.createWritable();
            await source.pipeTo(pipeTarget);
            assertEq(await (await pipedFile.getFile()).text(), "chunk-1:chunk-2", "pipeTo commits chunks");

            // Errored ReadableStream piped to FileSystemWritableFileStream aborts & rolls back, releasing lock
            const rollbackFile = await root.getFileHandle("rollback.txt", { create: true });
            const seed = await rollbackFile.createWritable();
            await seed.write("original");
            await seed.close();

            const failingSource = new ReadableStream({
              start(controller) {
                controller.enqueue("partial-overwrite");
                controller.error(new Error("boom"));
              }
            });
            const failingTarget = await rollbackFile.createWritable();
            let pipeFailed = false;
            try { await failingSource.pipeTo(failingTarget); } catch (_) { pipeFailed = true; }
            assert(pipeFailed, "pipeTo rejects on errored readable");
            assertEq(await (await rollbackFile.getFile()).text(), "original", "aborted pipeTo preserves original file");
            // Lock was released so a new writable succeeds
            const afterRollback = await rollbackFile.createWritable({ keepExistingData: true });
            await afterRollback.seek(8);
            await afterRollback.write("!");
            await afterRollback.close();
            assertEq(await (await rollbackFile.getFile()).text(), "original!", "lock released after rollback");
            """
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test("FileSystemDirectoryHandle supports entries(), keys(), values(), and Symbol.asyncIterator")
    func directoryAsyncIteration() async throws {
        let result = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            assertEq(FileSystemDirectoryHandle.prototype[Symbol.asyncIterator], FileSystemDirectoryHandle.prototype.entries, "Symbol.asyncIterator === entries");

            const dir = await root.getDirectoryHandle("items", { create: true });
            await dir.getFileHandle("beta.txt", { create: true });
            await dir.getDirectoryHandle("alpha-sub", { create: true });
            const nested = await dir.getDirectoryHandle("alpha-sub");
            await nested.getFileHandle("deep.txt", { create: true });
            await dir.getFileHandle("gamma.txt", { create: true });

            // for await...of (uses Symbol.asyncIterator -> [name, handle])
            const entryPairs = [];
            for await (const [name, handle] of dir) {
              entryPairs.push(name + ":" + handle.kind + ":" + handle.name);
            }
            assertEq(entryPairs.join("|"), "alpha-sub:directory:alpha-sub|beta.txt:file:beta.txt|gamma.txt:file:gamma.txt", "entries async iteration (direct children only)");

            // keys()
            const keys = [];
            for await (const key of dir.keys()) keys.push(key);
            assertEq(keys.join(","), "alpha-sub,beta.txt,gamma.txt", "keys()");

            // values()
            const values = [];
            for await (const handle of dir.values()) values.push(handle.kind + "/" + handle.name);
            assertEq(values.join(","), "directory/alpha-sub,file/beta.txt,file/gamma.txt", "values()");

            // Early break calls return() cleanly
            const iter = dir.entries();
            const first = await iter.next();
            assertEq(first.done, false, "first not done");
            assertEq(first.value[0], "alpha-sub", "first entry");
            const stopped = await iter.return("done-early");
            assertEq(stopped.done, true, "return marks done");
            assertEq(stopped.value, "done-early", "return echoes value");
            const afterStop = await iter.next();
            assertEq(afterStop.done, true, "next after return stays done");

            // Iterating a removed directory rejects with NotFoundError
            const removed = await root.getDirectoryHandle("ephemeral", { create: true });
            await root.removeEntry("ephemeral");
            await assertRejects(removed.keys().next(), "NotFoundError", "removed directory iteration");
            """
        )
        #expect(result == "ok", Comment(rawValue: result))
    }

    @Test(
        "FileSystemFileHandle.move() supports rename, cross-directory move, atomic overwrite, and error checks"
    )
    func fileHandleMove() async throws {
        let result = try await runPage(
            """
            const root = await navigator.storage.getDirectory();
            const sub = await root.getDirectoryHandle("sub", { create: true });

            // Create and populate file
            const file = await root.getFileHandle("a.txt", { create: true });
            const w = await file.createWritable();
            await w.write("payload");
            await w.close();

            // 1. Rename in same directory: move(newName)
            await file.move("b.txt");
            assertEq(file.name, "b.txt", "handle name updated after rename");
            assertEq((await root.resolve(file)).join("/"), "b.txt", "handle path updated");
            assertEq(await (await file.getFile()).text(), "payload", "contents preserved after rename");
            await assertRejects(root.getFileHandle("a.txt"), "NotFoundError", "old name removed");
            const fetchedB = await root.getFileHandle("b.txt");
            assertEq(await file.isSameEntry(fetchedB), true, "same entry after rename");

            // 2. Move into another directory keeping current name: move(dir)
            await file.move(sub);
            assertEq(file.name, "b.txt", "name preserved when moving to dir");
            assertEq((await root.resolve(file)).join("/"), "sub/b.txt", "path inside sub");
            await assertRejects(root.getFileHandle("b.txt"), "NotFoundError", "removed from root");
            assertEq(await (await file.getFile()).text(), "payload", "contents preserved after dir move");

            // 3. Move to another directory with new name overwriting existing file atomically
            const target = await root.getFileHandle("dest.txt", { create: true });
            const tw = await target.createWritable();
            await tw.write("old-dest");
            await tw.close();

            await file.move(root, "dest.txt");
            assertEq(file.name, "dest.txt", "renamed and moved back to root");
            assertEq(await (await file.getFile()).text(), "payload", "overwrote destination contents");
            await assertRejects(sub.getFileHandle("b.txt"), "NotFoundError", "removed from sub");

            // 4. Self-move is a no-op
            await file.move("dest.txt");
            assertEq(await (await file.getFile()).text(), "payload", "self-move preserves data");

            // 5. Validation & error handling
            await assertRejects(file.move(""), "TypeError", "empty name rejected");
            await assertRejects(file.move(".."), "TypeError", "dotdot name rejected");
            await assertRejects(file.move("a/b"), "TypeError", "slash name rejected");
            await assertRejects(file.move(root, "sub"), "InvalidModificationError", "cannot overwrite directory");

            // Moving a locked file rejects with NoModificationAllowedError
            const lockStream = await file.createWritable({ keepExistingData: true });
            await assertRejects(file.move("locked-rename.txt"), "NoModificationAllowedError", "locked source rejects");
            await lockStream.abort();

            // Overwriting a locked destination rejects with NoModificationAllowedError
            const lockedDest = await root.getFileHandle("locked.txt", { create: true });
            const destLock = await lockedDest.createWritable();
            await assertRejects(file.move("locked.txt"), "NoModificationAllowedError", "locked dest rejects");
            await destLock.abort();

            // Moving into a removed destination directory rejects with NotFoundError
            const goneDir = await root.getDirectoryHandle("gone", { create: true });
            await root.removeEntry("gone");
            await assertRejects(file.move(goneDir, "x.txt"), "NotFoundError", "missing dest dir rejects");
            """
        )
        #expect(result == "ok", Comment(rawValue: result))
    }
}
