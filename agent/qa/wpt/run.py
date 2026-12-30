import argparse
import asyncio
import hashlib
import json
import logging
import os
import random
import sys
import uuid
from contextlib import ExitStack, contextmanager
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


def references(url, links, fuzzy):
    """Resolve manifest v9 overrides before sending each direct edge to Swift."""
    limits = {}
    if not isinstance(fuzzy, list):
        return None
    for rule in fuzzy:
        match rule:
            case [key, [[lo, hi], [few, many]]] if all(
                type(n) is int for n in (lo, hi, few, many)
            ):
                # The comparison worker decodes both intervals as Swift Int.
                if not (
                    0 <= lo <= hi <= sys.maxsize and 0 <= few <= many <= sys.maxsize
                ):
                    return None
            case _:
                return None
        if key is not None:
            if not isinstance(key, list) or key[:1] != [url] or key[1:] not in links:
                return None
            key = tuple(key[1:])
        if key in limits:
            return None
        limits[key] = {"channel": [lo, hi], "pixels": [few, many]}
    return [
        {
            "url": path,
            "relation": relation,
            "fuzzy": limits.get((path, relation), limits.get(None)),
        }
        for path, relation in links
    ]


def inventory(manifest):
    if manifest["version"] != 9:
        raise ValueError("Expected manifest v9")
    for kind, tree in manifest["items"].items():
        if kind == "support":
            continue
        for path, item in leaves(tree):
            url = "/" + item[0] if item[0] else path
            meta = item[-1]
            refs = (
                references(url, item[1], meta.get("fuzzy", []))
                if kind == "reftest"
                else []
            )
            skip = (
                kind not in ("testharness", "reftest", "crashtest", "test262")
                or meta.get("jsshell")
                or refs is None
                or meta.get("viewport_size")
                or meta.get("dpi")
            )
            yield {
                "kind": kind,
                "url": url,
                "refs": refs or [],
                "seconds": 60 if meta.get("timeout") == "long" else 10,
                "skip": bool(skip),
                "testdriver": bool(meta.get("testdriver")),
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


@contextmanager
def http_servers(serve, logger, config, routes):
    # Bind both ports on the OS, then publish those exact values for .sub files.
    host = config.browser_host
    with ExitStack() as stack:
        ports = []
        for _ in range(2):
            server = serve.start_http_server(
                logger, host, 0, config.paths, routes, True, config
            )
            server.start()
            stack.callback(server.stop)
            ports.append(server.port)
        config.ports["http"] = ports
        yield f"http://{host}:{ports[0]}/", ports[1]


async def run(args, base, alternate_port):
    data = args.manifest.read_bytes()
    jobs = list(inventory(json.loads(data)))
    random.Random(1401).shuffle(jobs)
    signature = hashlib.sha256(
        data
        + WORKER.read_bytes()
        + Path(__file__).read_bytes()
        + (HERE / "report.js").read_bytes()
        + (HERE / "driver.js").read_bytes()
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
                                WORKER,
                                base,
                                stdin=-1,
                                stdout=-1,
                                stderr=-3,
                                env={
                                    **os.environ,
                                    "BROWSER_WPT_ALTERNATE_PORT": str(alternate_port),
                                },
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
    b.browser_host = "127.0.0.1"
    with (
        b as config,
        serve.stash.StashServer(("127.0.0.1", 0), authkey=str(uuid.uuid4())),
    ):
        routes = serve.RoutesBuilder()
        for script, name in (
            ("report.js", "testharnessreport.js"),
            ("driver.js", "testdriver-vendor.js"),
        ):
            routes.add_static(
                str(HERE / script), {}, "text/javascript", "/resources/" + name
            )
        with http_servers(serve, logger, config, routes.get_routes()) as (
            base,
            alternate_port,
        ):
            asyncio.run(run(args, base, alternate_port))


if __name__ == "__main__":
    main()
