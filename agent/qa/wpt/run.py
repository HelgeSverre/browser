import argparse
import asyncio
import hashlib
import json
import logging
import random
import sys
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
WORKER = HERE.parents[1] / "output/wpt-worker"


def leaves(tree, prefix=""):
    for key, value in tree.items():
        path = prefix + "/" + key
        if isinstance(value, dict):
            yield from leaves(value, path)
        else:
            for item in value[1:]:
                yield path, item


def inventory(manifest):
    if manifest["version"] != 9:
        raise ValueError("Expected manifest v9")
    for kind, tree in manifest["items"].items():
        if kind == "support":
            continue
        for path, item in leaves(tree):
            url = "/" + item[0] if item[0] else path
            meta = item[-1]
            refs = item[1] if kind == "reftest" else []
            skip = (
                kind not in ("testharness", "reftest", "crashtest", "test262")
                or meta.get("jsshell")
                or meta.get("fuzzy")
                or meta.get("viewport_size")
                or meta.get("dpi")
            )
            yield {
                "kind": kind,
                "url": url,
                "refs": refs,
                "seconds": 60 if meta.get("timeout") == "long" else 10,
                "skip": bool(skip),
            }


def prepare_output(output, signature):
    output.mkdir(exist_ok=True)
    key = output / "signature"
    results = output / "results.jsonl"
    if results.exists() and not key.exists():
        raise ValueError(
            "Refusing results without a resume signature; use a new output directory"
        )
    if key.exists() and key.read_text() != signature:
        raise ValueError("Use a new output directory for a changed runner or manifest")
    key.write_text(signature)
    return results


async def run(args, base):
    data = args.manifest.read_bytes()
    jobs = list(inventory(json.loads(data)))
    random.Random(1401).shuffle(jobs)
    signature = hashlib.sha256(
        data
        + WORKER.read_bytes()
        + Path(__file__).read_bytes()
        + (HERE / "report.js").read_bytes()
    ).hexdigest()
    results = prepare_output(args.output, signature)
    done = set()
    if results.exists():
        for line in results.read_text().splitlines():
            row = json.loads(line)
            done.add(row["id"])
    print(len(jobs), "entries;", len(done), "already recorded", flush=True)
    todo = iter(
        (i, j)
        for i, j in enumerate(jobs)
        if i not in done and j["url"].startswith(args.prefix)
    )
    with results.open("a", buffering=1) as log:

        async def worker():
            proc = None

            async def stop():
                nonlocal proc
                if proc:
                    if proc.returncode is None:
                        try:
                            proc.kill()
                        except ProcessLookupError:
                            pass
                    await proc.wait()
                    proc = None

            try:
                for i, job in todo:
                    if job["skip"]:
                        row = {"status": "SKIP"}
                    else:
                        if proc is None:
                            batch = 0
                            proc = await asyncio.create_subprocess_exec(
                                WORKER, base, stdin=-1, stdout=-1, stderr=-3
                            )
                        try:
                            async with asyncio.timeout(job["seconds"] + 1):
                                proc.stdin.write(json.dumps(job).encode() + b"\n")
                                await proc.stdin.drain()
                                while True:
                                    line = await proc.stdout.readline()
                                    if not line:
                                        raise EOFError
                                    if line.startswith(b"WPT:"):
                                        row = json.loads(line[4:])
                                        batch += 1
                                        if batch >= 100:
                                            await stop()
                                        break
                        except TimeoutError:
                            row = {"status": "TIMEOUT"}
                            await stop()
                        except (EOFError, ConnectionError, ValueError):
                            row = {"status": "CRASH"}
                            await stop()
                    log.write(
                        json.dumps(dict(id=i, kind=job["kind"], url=job["url"], **row))
                        + "\n"
                    )
            finally:
                await stop()

        async with asyncio.TaskGroup() as group:
            for _ in range(args.jobs):
                group.create_task(worker())


def main():
    p = argparse.ArgumentParser()
    p.add_argument("root", type=Path)
    p.add_argument("manifest", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--prefix", default="/")
    args = p.parse_args()
    sys.path.insert(0, str(args.root.resolve()))
    import tools.localpaths  # noqa: F401
    from tools.serve import serve

    logger = logging.getLogger()
    b = serve.build_config(logger, doc_root=str(args.root.resolve()))
    with (
        b as config,
        serve.stash.StashServer(("127.0.0.1", 0), authkey=str(uuid.uuid4())),
    ):
        routes = serve.RoutesBuilder()
        routes.add_static(
            str(HERE / "report.js"),
            {},
            "text/javascript",
            "/resources/testharnessreport.js",
        )
        server = serve.start_http_server(
            logger, "127.0.0.1", 0, config.paths, routes.get_routes(), True, config
        )
        server.start()
        try:
            asyncio.run(run(args, f"http://127.0.0.1:{server.port}/"))
        finally:
            server.stop()


if __name__ == "__main__":
    main()
