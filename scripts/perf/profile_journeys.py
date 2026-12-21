#!/usr/bin/env python3
"""Local automated component workloads. Hosted diagnostics, never frame timing."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import local_profile as profile

ORDER = ["P02", "P03", "P04", "P05", "P06", "P07", "P09", "P10", "P12"]


def validate(rows, inventory, visible, long=False):
    if any(not isinstance(row, dict) for row in rows) or [row.get("id") for row in rows] != ORDER:
        raise ValueError("Missing or reordered scenarios")
    for row in rows:
        ms, busy = row.get("ms"), row.get("busyMs")
        metrics = row.get("metrics")
        if (row.get("inventory") != inventory or row.get("visible") is not visible
                or row.get("complete") is not True or type(ms) not in (int, float)
                or type(busy) not in (int, float) or not 0 < busy <= ms < 1_200_000
                or type(row.get("gridBodies")) is not int or row["gridBodies"] < 0
                or not isinstance(metrics, dict)
                or any(type(v) is not int or v < 0 for v in metrics.values())):
            raise ValueError(f"Invalid scenario {row['id']}")
    by_id = {row["id"]: row for row in rows}
    for key in ("P05", "P09"):
        values = by_id[key]["metrics"]
        if not values.get("preheatBatches") or not values.get("thumbnailReads"):
            raise ValueError("Missing thumbnail work")
    refresh = by_id["P10"]["metrics"]
    memory = by_id["P12"]["metrics"]
    if (by_id["P07"]["metrics"].get("previews") != 3
            or by_id["P09"]["metrics"].get("completedAtScroll") != 4
            or refresh.get("countQueries") != 1 or refresh.get("gridRefreshes") != 0
            or refresh.get("gridLoads") != 0 or "unrelatedRowChanges" not in refresh
            or not 0 <= refresh.get("scopeReadsOutsideJuly", -1) <= refresh.get("scopeReads", -1)
            or not memory.get("cycles") or not memory.get("firstResidentBytes")
            or not memory.get("lastResidentBytes")
            or memory.get("peakSampledResidentBytes", 0) < max(memory["firstResidentBytes"], memory["lastResidentBytes"])
            or by_id["P02"]["ms"] < (60000 if long else 1000)
            or (by_id["P12"]["ms"] < 600000 if long else memory["cycles"] != 3)):
        raise ValueError("Missing workload evidence or wrong duration")
    return [f"P10 {key} = {refresh[key]}" for key in ("unrelatedRowChanges", "scopeReadsOutsideJuly")
            if refresh[key]]


def run(args, folder):
    machine = profile.conditions()
    if args.visible and machine["locked"]:
        raise ValueError("Display locked. Visible scenarios unavailable.")
    with tempfile.TemporaryDirectory(prefix="pe-journeys-") as work:
        directory = Path(work)
        build = profile.xcode(directory)
        profile.run_command(build + ["build-for-testing"], profile.ROOT, folder / "build.log", 1200)
        manifest = dict(build=profile.identity(profile.ROOT, directory),
                        xcode=profile.output("xcodebuild", "-version"), conditions=machine,
                        inventory=args.inventory, visible=args.visible, long=args.long)
        profile.save(folder / "manifest.json", manifest)
        env = dict(os.environ, TEST_RUNNER_PE_JOURNEY=str(args.inventory),
                   TEST_RUNNER_PE_VISIBLE=str(int(args.visible)), TEST_RUNNER_PE_LONG=str(int(args.long)))
        log = folder / "journey.log"
        profile.run_command(build + ["-only-testing:photo-exportTests/ProfileJourneys/scripted()",
                                     "test-without-building"], profile.ROOT, log,
                            1100 if args.long else 180, env)
        if profile.conditions() != machine:
            raise ValueError("Lock or power state changed")
        with log.open() as stream:
            rows = [json.loads(line[len("JOURNEY "):]) for line in stream if line.startswith("JOURNEY ")]
        return rows, validate(rows, args.inventory, args.visible, args.long)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--inventory", type=int, choices=[1000, 50000, 500000], default=1000)
    parser.add_argument("--long", action="store_true", help="60 seconds idle and 10 minutes navigation")
    parser.add_argument("--visible", action="store_true", help="require an unlocked display")
    args = parser.parse_args()
    if os.environ.get("CI"):
        parser.error("journeys are local only")
    folder = args.output.resolve()
    folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    try:
        rows, findings = run(args, folder)
    except (OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        profile.save(folder / "results.json", dict(status="invalid", reason=str(exc)))
        print(exc, file=sys.stderr)
        return 1
    profile.save(folder / "results.json", dict(status="verified", findings=findings, scenarios=rows))
    lines = ["# Hosted interaction checks", "",
             "Elapsed times include scripted waits and verification. Frame metrics are unavailable.", "",
             "| Scenario | Elapsed ms | Main loop active ms | Grid bodies |",
             "| --- | ---: | ---: | ---: |"]
    for row in rows:
        lines.append(f"| {row['id']} | {row['ms']:.1f} | {row['busyMs']:.1f} | {row['gridBodies']} |")
    lines.extend(["", "P07 changes selection through the model. P10 includes overlapping inventory work.",
                  "Scope reads outside July can include other work already in progress.",
                  "", "## Observations", ""])
    lines.extend(findings or ["No unrelated row or scope activity observed during P10."])
    lines.extend(["", "P12 resident memory samples in bytes", "",
                  json.dumps(rows[-1]["metrics"], sort_keys=True)])
    (folder / "summary.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
