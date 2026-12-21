import unittest
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

from run import inventory, prepare_output
from summary import metrics, reconcile


class ScoreTests(unittest.TestCase):
    def setUp(self):
        self.jobs = list(
            inventory(
                {
                    "version": 9,
                    "items": {
                        "testharness": {
                            "dom": {
                                "a.html": [
                                    "hash",
                                    [None, {}],
                                    ["dom/a.html?b", {"timeout": "long"}],
                                ],
                                "b.js": ["hash", [None, {"jsshell": True}]],
                            }
                        },
                        "reftest": {
                            "css": {
                                "a.html": ["hash", [None, [["/ref.html", "=="]], {}]]
                            }
                        },
                        "support": {"ref.html": ["hash", []]},
                    },
                }
            )
        )

    def row(self, index, status, **values):
        job = self.jobs[index]
        return {
            "id": index,
            "kind": job["kind"],
            "url": job["url"],
            "status": status,
            **values,
        }

    def test_variants_and_reference(self):
        self.assertEqual(len(self.jobs), 4)
        self.assertEqual(self.jobs[1]["url"], "/dom/a.html?b")
        self.assertEqual(self.jobs[1]["seconds"], 60)
        self.assertEqual(self.jobs[3]["refs"], [["/ref.html", "=="]])

    def test_counts_separate_pages_and_subtests(self):
        rows = [
            self.row(2, "SKIP"),
            self.row(0, "FAIL", passed=2, total=3),
            self.row(1, "TIMEOUT"),
        ]
        groups = reconcile(self.jobs, rows)
        dom = metrics(groups["testharness", "dom"])
        self.assertEqual(dom, metrics(groups["testharness", "ALL"]))
        self.assertEqual(dom["attempted"], 2)
        self.assertEqual(dom["subtest_pct"], 66.67)
        self.assertEqual(dom["success_pct"], 0)
        self.assertEqual(groups["reftest", "css"]["PENDING"], 1)
        self.assertEqual(metrics(groups["reftest", "ALL"])["success_pct"], "")

    def test_invalid_records(self):
        row = self.row(0, "CRASH")
        for rows in [
            [row, row],
            [row | {"url": "/wrong"}],
            [self.row(0, "SKIP")],
            [self.row(1, "PASS", passed=2, total=1)],
        ]:
            with self.assertRaises(ValueError):
                reconcile(self.jobs, rows)

    def test_resume_requires_the_original_signature(self):
        with TemporaryDirectory() as directory:
            output = Path(directory)
            results = output / "results.jsonl"
            results.write_text('{"id": 1}\n')
            with self.assertRaisesRegex(ValueError, "resume signature"):
                prepare_output(output, "first")

            results.unlink()
            self.assertEqual(prepare_output(output, "first"), results)
            self.assertEqual((output / "signature").read_text(), "first")
            with self.assertRaisesRegex(ValueError, "new output directory"):
                prepare_output(output, "second")

    def test_reftest_relations_require_all_negative_and_one_positive_match(self):
        source = Path(__file__).with_name("Swift") / "ReftestOutcome.swift"
        with TemporaryDirectory() as directory:
            main = Path(directory) / "main.swift"
            main.write_text(
                """
                let outcomes = [
                    ReftestOutcome.evaluate([.init(relation: "==", identical: true, solid: false), .init(relation: "!=", identical: false, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "==", identical: true, solid: false), .init(relation: "!=", identical: true, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "==", identical: false, solid: false), .init(relation: "!=", identical: false, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "!=", identical: false, solid: false)]),
                ]
                print(outcomes.map(\\.rawValue).joined(separator: ","))
                """
            )
            executable = Path(directory) / "outcome"
            run(["swiftc", source, main, "-o", executable], check=True)
            result = run([executable], check=True, capture_output=True, text=True)
        self.assertEqual(result.stdout.strip(), "MATCH,MISMATCH,MISMATCH,MATCH")
