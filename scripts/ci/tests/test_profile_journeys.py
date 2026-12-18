"""Fixture-only tests. No UI, Xcode or timing runs on CI."""
import importlib.util
import pathlib
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / "perf/profile_journeys.py"
SPEC = importlib.util.spec_from_file_location("profile_journeys", SCRIPT)
journeys = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(journeys)


class Tests(unittest.TestCase):
    def test_require_exact_journey(self):
        rows = [dict(id=key, ms=1050, busyMs=100, gridBodies=1, metrics={}, inventory=1000, visible=False, complete=True)
                for key in journeys.ORDER]
        by_id = {row["id"]: row["metrics"] for row in rows}
        for key in ["P05", "P09"]:
            by_id[key].update(preheatBatches=1, thumbnailReads=10)
        by_id["P07"]["previews"] = 3
        by_id["P09"]["completedAtScroll"] = 4
        by_id["P10"].update(countQueries=1, gridRefreshes=0, gridLoads=0,
                            unrelatedRowChanges=0, scopeReads=2, scopeReadsOutsideJuly=1)
        by_id["P12"].update(cycles=3, firstResidentBytes=10, lastResidentBytes=10,
                            peakSampledResidentBytes=10)
        self.assertEqual(journeys.validate(rows, 1000, False), ["P10 scopeReadsOutsideJuly = 1"])
        with self.assertRaises(ValueError):
            journeys.validate(rows, 1000, False, long=True)
        for key in ("busyMs", "gridBodies", "metrics"):
            with self.assertRaises(ValueError):
                journeys.validate([dict(rows[0], **{key: None})] + rows[1:], 1000, False)
        for broken in ("cycles", "lastResidentBytes"):
            with self.assertRaises(ValueError):
                journeys.validate(rows[:-1] + [dict(rows[-1], metrics=dict(by_id["P12"], **{broken: 0}))],
                                  1000, False)
        for bad in (rows[1:], rows + rows, rows[::-1], [dict(rows[0], complete=False)] + rows[1:],
                    [dict(rows[0], ms=float("nan"))] + rows[1:]):
            with self.assertRaises(ValueError):
                journeys.validate(bad, 1000, False)
        with self.assertRaises(ValueError):
            journeys.validate(rows, 50000, False)
        with self.assertRaises(ValueError):
            journeys.validate(rows, 1000, True)
