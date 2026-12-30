import unittest
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import Mock

from run import http_servers, inventory, prepare_output
from summary import metrics, reconcile


class ServerTests(unittest.TestCase):
    def test_ports_and_cleanup(self):
        config = SimpleNamespace(
            browser_host="127.0.0.1", paths={}, ports={"http": [8000, 8001]}
        )
        serve = Mock()
        first, second = Mock(port=49300), Mock(port=49301)
        serve.start_http_server.side_effect = [first, second]
        with (
            self.assertRaises(KeyboardInterrupt),
            http_servers(serve, None, config, []) as endpoints,
        ):
            self.assertEqual(endpoints, ("http://127.0.0.1:49300/", 49301))
            self.assertEqual(config.ports["http"], [49300, 49301])
            raise KeyboardInterrupt
        first.stop.assert_called_once()
        second.stop.assert_called_once()

    def test_alternate_bind_failure_stops_primary(self):
        config = SimpleNamespace(browser_host="127.0.0.1", paths={}, ports={})
        serve, first = Mock(), Mock(port=49300)
        serve.start_http_server.side_effect = [first, OSError]
        with self.assertRaises(OSError), http_servers(serve, None, config, []):
            self.fail("unexpected successful bind")
        first.stop.assert_called_once()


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
        self.assertEqual(
            self.jobs[3]["refs"],
            [{"url": "/ref.html", "relation": "==", "fuzzy": None}],
        )

    def test_reference_specific_fuzzy_range_precedes_the_default(self):
        links = [["/a.html", "=="], ["/b.html", "!="]]
        key = ["/test.html", "/a.html", "=="]
        ranges = [[2, 5], [1, 100]]
        default = [[0, 1], [0, 10]]
        meta = {"fuzzy": [[key, ranges], [None, default]]}
        test = ["hash", [None, links, meta]]
        manifest = {"version": 9, "items": {"reftest": {"test.html": test}}}
        job = next(inventory(manifest))
        self.assertFalse(job["skip"])
        self.assertEqual(
            job["refs"][0]["fuzzy"], {"channel": [2, 5], "pixels": [1, 100]}
        )
        self.assertEqual(
            job["refs"][1]["fuzzy"], {"channel": [0, 1], "pixels": [0, 10]}
        )

        meta["fuzzy"] = [[key, ranges]]
        self.assertIsNone(next(inventory(manifest))["refs"][1]["fuzzy"])
        for unsupported in [
            [[None, [[5, 3], [0, 1]]]],
            [[None, [[2], [0, 1]]]],
            [[["/test.html", "/c.html", "=="], ranges]],
        ]:
            meta["fuzzy"] = unsupported
            self.assertTrue(next(inventory(manifest))["skip"])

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
                func check(_ channel: ClosedRange<Int>, _ pixels: ClosedRange<Int>,
                           _ observed: [(Int, Int, Bool)]) {
                    let ref = ReftestReference(url: "/ref", relation: "==",
                                               fuzzy: .init(channel: channel, pixels: pixels))
                    for (maximum, count, matches) in observed {
                        precondition(ref.matches(maximum: maximum, count: count) == matches)
                    }
                }
                check(2...5, 3...7, [
                    (2, 3, true), (5, 7, true), (1, 4, false), (6, 4, false),
                    (3, 2, false), (3, 8, false), (0, 0, false)
                ])
                check(0...2, 3...7, [(0, 0, true), (1, 2, false)])
                check(2...5, 0...7, [(0, 0, true), (1, 1, false)])
                let exact = ReftestReference(url: "/ref", relation: "==", fuzzy: nil)
                precondition(exact.matches(maximum: 0, count: 0))
                precondition(!exact.matches(maximum: 1, count: 1))
                let outcomes = [
                    ReftestOutcome.evaluate([.init(relation: "==", matches: true, solid: false), .init(relation: "!=", matches: false, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "==", matches: true, solid: false), .init(relation: "!=", matches: true, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "==", matches: false, solid: false), .init(relation: "!=", matches: false, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "!=", matches: false, solid: false)]),
                    ReftestOutcome.evaluate([.init(relation: "==", matches: true, solid: true)]),
                ]
                print(outcomes.map(\\.rawValue).joined(separator: ","))
                """
            )
            executable = Path(directory) / "outcome"
            run(["swiftc", source, main, "-o", executable], check=True)
            result = run([executable], check=True, capture_output=True, text=True)
        self.assertEqual(result.stdout.strip(), "MATCH,MISMATCH,MISMATCH,MATCH,SOLID")
