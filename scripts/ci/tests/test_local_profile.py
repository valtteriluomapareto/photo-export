"""Replay synthetic P08 evidence without building, timing or touching Photos."""
import copy
import importlib.util
import pathlib
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "perf/local_profile.py"
SPEC = importlib.util.spec_from_file_location("local_profile", SCRIPT)
profile = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(profile)


class ProofTests(unittest.TestCase):
    def setUp(self):
        self.plan = profile.schedule("prove", ["a", "a"])
        self.samples = []
        for step in self.plan:
            delay = 600 if step["mode"] == "delay" else 0
            busy = None if step["mode"] == "off" else 1000 + delay
            self.samples.append(dict(step, busyMs=busy, wallMs=4000 + delay,
                                     committed=60, outcome="complete"))

    def verdict(self, samples):
        return profile.analyze(self.plan, samples)["verdict"]

    def test_each_process_has_one_build_and_warms_before_measurement(self):
        for action in ("prove", "compare"):
            plan = profile.schedule(action, ["a", "b"])
            blocks = list(profile.blocks(plan, action))
            self.assertEqual(len(blocks), 12)
            self.assertEqual(sum(blocks, []), plan)
            for block in blocks:
                self.assertEqual(block[0]["group"], "warmup")
                self.assertEqual(len({s["build"] for s in block}), 1)

    def test_pacing_and_run_loop_suspension_are_observable(self):
        for wall, busy in [(100, 50), (4000, 4000), (4000, 3000)]:
            samples = copy.deepcopy(self.samples)
            for row in samples:
                if row["layout"] == "noUI":
                    row.update(wallMs=wall, busyMs=busy)
            self.assertEqual(self.verdict(samples), "invalid")

    def test_controls(self):
        self.assertEqual(self.verdict(self.samples), "pass")
        for group in ("same", "delay", "overhead", "noUI"):
            group_rows = [s for s in self.plan if s["group"] == group]
            self.assertEqual(len(group_rows), 12)
            self.assertEqual([s["side"] for s in group_rows[::2]], list("ABABAB"))
        for row in self.samples:
            if row["mode"] == "delay":
                row["busyMs"] = 1000
        self.assertEqual(self.verdict(self.samples), "inconclusive")

    def test_delay_requires_elapsed_confirmation(self):
        for row in self.samples:
            if row["mode"] == "delay":
                row["wallMs"] = 4000
        self.assertEqual(self.verdict(self.samples), "inconclusive")

    def test_noise_and_overhead(self):
        for key in ("same", "overhead"):
            rows = copy.deepcopy(self.samples)
            for row in rows:
                if row["group"] == key and row["side"] == "B":
                    row["wallMs"] += 500
                    if row["busyMs"] is not None:
                        row["busyMs"] += 300
            self.assertEqual(self.verdict(rows), "inconclusive")

    def test_malformed_runs_never_pass(self):
        for rows in [self.samples[:-1], self.samples[1:], self.samples * 2,
                     list(reversed(self.samples)), []]:
            self.assertEqual(self.verdict(rows), "invalid")
        for field, value in [("committed", 59), ("outcome", "cancelled"), ("build", "other"),
                             ("layout", "unknown"), ("fixture", "changed"), ("seq", 0),
                             ("busyMs", float("nan")), ("wallMs", float("inf")),
                             ("busyMs", -1), ("busyMs", 9000), ("busyMs", None)]:
            rows = copy.deepcopy(self.samples)
            rows[5][field] = value
            self.assertEqual(self.verdict(rows), "invalid", field)

    def test_paired_comparison(self):
        plan = profile.schedule("compare", ["a", "b"])
        rows = [dict(step, busyMs=1000, wallMs=4000, committed=60, outcome="complete")
                for step in plan]
        for delta, expected in [(0, "pass"), (180, "inconclusive"), (600, "regression")]:
            for row in rows:
                if row["side"] == "B" and row["layout"] == "fullWindow":
                    row["busyMs"] = 1000 + delta
            self.assertEqual(profile.analyze(plan, rows)["verdict"], expected)
