"""Reconcile every result with its manifest entry, including partial runs."""

import argparse
import csv
import json
import random
from collections import Counter, defaultdict
from pathlib import Path

from run import inventory

STATUSES = {
    "testharness": ("PASS", "FAIL"),
    "test262": ("PASS", "FAIL"),
    "reftest": ("MATCH", "MISMATCH", "SOLID"),
    "crashtest": ("LOADED",),
}
COMMON = ("ERROR", "CRASH", "TIMEOUT", "SKIP", "PENDING")
FIELDS = (
    "entries",
    "attempted",
    "success",
    "success_pct",
    "passed",
    "total",
    "subtest_pct",
    *dict.fromkeys(s for group in STATUSES.values() for s in group),
    *COMMON,
)


def percent(value, n):
    return round(value * 100 / n, 2) if n else ""


def reconcile(jobs, rows):
    results = {}
    for row in rows:
        index = row["id"]
        if index in results or not 0 <= index < len(jobs):
            raise ValueError(f"Invalid or duplicate result {index}")
        job = jobs[index]
        kind = job["kind"]
        state = row["status"]
        if (row["kind"], row["url"]) != (kind, job["url"]):
            raise ValueError(f"Manifest mismatch at {index}")
        if (state == "SKIP") != job["skip"] or state not in (
            *STATUSES.get(kind, ()),
            *COMMON[:-1],
        ):
            raise ValueError(f"Unexpected status at {index}")
        if not 0 <= row.get("passed", 0) <= row.get("total", 0):
            raise ValueError(f"Invalid counts at {index}")
        results[index] = row
    groups = defaultdict(Counter)
    for index, job in enumerate(jobs):
        kind = job["kind"]
        category = job["url"].split("/")[1].split("?")[0]
        row = results.get(index, {"status": "PENDING"})
        for name in ("ALL", category):
            counts = groups[kind, name]
            counts["entries"] += 1
            counts[row["status"]] += 1
            counts["passed"] += row.get("passed", 0)
            counts["total"] += row.get("total", 0)
    return groups


def metrics(counts):
    result = counts.copy()
    result["attempted"] = counts["entries"] - counts["SKIP"] - counts["PENDING"]
    result["success"] = counts["PASS"] + counts["MATCH"] + counts["LOADED"]
    result["success_pct"] = percent(result["success"], result["attempted"])
    result["subtest_pct"] = percent(counts["passed"], counts["total"])
    return result


def summarize(manifest, output):
    jobs = list(inventory(json.loads(manifest.read_bytes())))
    random.Random(1401).shuffle(jobs)
    with (output / "results.jsonl").open() as f:
        groups = reconcile(jobs, map(json.loads, f))
    data = []
    with (output / "categories.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["suite", "category", *FIELDS])
        for (kind, category), counts in sorted(groups.items()):
            values = metrics(counts)
            row = [kind, category, *(values[field] for field in FIELDS)]
            writer.writerow(row)
            data.append(dict(zip(["suite", "category", *FIELDS], row, strict=True)))
            if category == "ALL":
                print(kind, dict(values))
    template = Path(__file__).with_name("categories.html").read_text()
    payload = json.dumps(data).replace("<", r"\u003c")
    (output / "categories.html").write_text(template.replace("/*DATA*/[]", payload))
    return groups


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    summarize(args.manifest, args.output)
