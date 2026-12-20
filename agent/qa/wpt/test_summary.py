import unittest

from run import inventory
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
