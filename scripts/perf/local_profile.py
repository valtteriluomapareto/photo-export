#!/usr/bin/env python3
"""Opt-in local P08 comparison. CI imports only the pure replay functions."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import signal
from statistics import median
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = "P08-2025-06-v1"
PAIRS = 6
# Coarse pilot sensitivity, fixed before running either control. Not a frame budget.
QUIET_MS = 150
CHANGE_MS = 300


def schedule(action, builds):
    trials = []
    def add(group, pair, side, layout, mode="normal"):
        trials.append(dict(fixture=FIXTURE, seq=len(trials), group=group, pair=pair,
                           side=side, build=builds[side == "B"], layout=layout, mode=mode))

    groups = ["same" if action == "prove" else "compare", "noUI"]
    if action == "prove":
        groups += ["delay", "overhead"]
    for pair in range(PAIRS):
        for side in ("AB" if pair % 2 == 0 else "BA"):
            add("warmup", pair, side, "fullWindow")
            for group in groups:
                layout = "noUI" if group == "noUI" else "fullWindow"
                mode = {"delay": "delay", "overhead": "off"}.get(group, "normal")
                add(group, pair, side, layout, mode if side == "B" else "normal")
    return trials


def valid_sample(step, row):
    if not isinstance(row, dict) or any(row.get(k) != v or type(row[k]) is not type(v)
                                        for k, v in step.items()):
        return False
    if row.get("outcome") != "complete" or row.get("committed") != 60:
        return False
    def positive(value):
        return type(value) in (float, int) and 0 < value < 600_000 and math.isfinite(value)
    wall = row.get("wallMs")
    busy = row.get("busyMs")
    if not positive(wall) or "busyMs" not in row:
        return False
    # Sixty sequential 50 ms suspensions. Even a failed observer can count a
    # synchronous pause, so independently require substantial excluded wait.
    if wall < (3599 if step["mode"] == "delay" else 2999):
        return False
    if step["mode"] == "off":
        return busy is None
    return positive(busy) and busy < wall and (step["layout"] != "noUI" or wall - busy >= 1500)


def analyze(plan, samples):
    if not plan or len(plan) != len(samples):
        return dict(verdict="invalid", reason="wrong sample count")
    for step, row in zip(plan, samples):
        if not valid_sample(step, row):
            return dict(verdict="invalid", reason=f"invalid sample {step['seq']}")
    groups = {}
    for name in dict.fromkeys(step["group"] for step in plan if step["group"] != "warmup"):
        key = "wallMs" if name == "overhead" else "busyMs"
        a, b = ([row[key] for row in samples if row["group"] == name and row["side"] == side]
                for side in "AB")
        differences = [y - x for x, y in zip(a, b)]
        center = median(differences)
        mad = median(abs(d - center) for d in differences)
        # One outlier may be reported without controlling the paired verdict.
        quiet = sum(abs(d) <= QUIET_MS for d in differences) >= PAIRS - 1
        state = "inconclusive"
        if name == "delay":
            elapsed = [[row["wallMs"] for row in samples
                        if row["group"] == name and row["side"] == side] for side in "AB"]
            if sum(300 <= d <= 900 and 300 <= y - x <= 900
                   for d, x, y in zip(differences, *elapsed)) >= PAIRS - 1:
                state = "detected"
        elif quiet:
            state = "pass"
        elif name in ("compare", "noUI") and "compare" in {step["group"] for step in plan}:
            if sum(d >= CHANGE_MS for d in differences) >= PAIRS - 1:
                state = "regression"
            elif sum(d <= -CHANGE_MS for d in differences) >= PAIRS - 1:
                state = "improvement"
        groups[name] = dict(metric=key, medianA=median(a), medianB=median(b), delta=center,
                            mad=mad, pairs=differences, status=state)
    statuses = {row["status"] for row in groups.values()}
    verdict = next((v for v in ("regression", "inconclusive") if v in statuses), "pass")
    return dict(verdict=verdict, groups=groups)


def output(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True, timeout=30).strip()


def conditions():
    session = output("ioreg", "-l", "-w0", "-d1")
    return dict(locked='"CGSSessionScreenIsLocked"=Yes' in session,
                power=output("pmset", "-g", "batt").splitlines()[0],
                lowPower=[line.strip() for line in output("pmset", "-g").splitlines()
                          if "lowpowermode" in line])


def run_command(command, root, log, timeout, env=None):
    with log.open("x") as stream:
        process = subprocess.Popen(command, cwd=root, env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            if process.wait(timeout=timeout):
                raise ValueError(f"{log.name} exited {process.returncode}")
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()


def xcode(directory):
    return ["caffeinate", "-di", "xcodebuild", "-project", "photo-export.xcodeproj",
            "-scheme", "photo-export", "-configuration", "Debug", "-destination",
            "platform=macOS", "-derivedDataPath", str(directory), "CODE_SIGNING_ALLOWED=NO",
            "SWIFT_OPTIMIZATION_LEVEL=-O"]


def identity(root, directory):
    app = directory / "Build/Products/Debug/Photo Export.app/Contents"
    tests = app / "PlugIns/photo-exportTests.xctest/Contents/MacOS/photo-exportTests"
    files = [app / "MacOS/Photo Export", tests, *sorted((app / "MacOS").glob("*.dylib"))]
    digest = hashlib.sha256()
    for path in files:
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return dict(binary=digest.hexdigest(), revision=output("git", "rev-parse", "HEAD", cwd=root),
                dirty=bool(output("git", "status", "--porcelain", cwd=root)))


def execute(root, directory, log, steps):
    env = dict(os.environ, TEST_RUNNER_PHOTO_EXPORT_PERF="1",
               TEST_RUNNER_PE_PROFILE_PLAN=json.dumps(steps, separators=(",", ":")))
    selector = "-only-testing:photo-exportTests/MainThreadExportBenchmark/pairedExport()"
    run_command(xcode(directory) + [selector, "test-without-building"], root, log,
                min(540, 75 + 12 * len(steps)), env)
    with log.open() as stream:
        return [json.loads(line.split("PE_SAMPLE ", 1)[1]) for line in stream
                if line.startswith("PE_SAMPLE ")]


def save(path, data):
    path.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")


def report(folder, result):
    save(folder / "results.json", result)
    lines = ["# P08 hosted export", "", f"**{result['verdict'].upper()}**",
             "", "Offscreen run-loop work only. Throughput, frame hitches and presentation latency are unavailable.",
             "P08 uses a ±150 ms agreement band and a 300 ms change threshold.",
             "The no-UI control is coarse. Smaller regressions can go undetected.",
             "", "All timings in milliseconds. Delta is the median paired B minus A.",
             "MAD is the median absolute deviation of paired differences.", "",
             "| Group | Metric | A | B | Delta | MAD | Result |",
             "| --- | --- | ---: | ---: | ---: | ---: | --- |"]
    for name, row in result.get("groups", {}).items():
        lines.append(f"| {name} | {row['metric']} | {row['medianA']:.1f} | {row['medianB']:.1f} "
                     f"| {row['delta']:+.1f} | {row['mad']:.1f} | {row['status']} |")
    if result.get("reason"):
        lines.extend(["", result["reason"]])
    (folder / "summary.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def blocks(plan, action):
    # Keep launch, warm-up and order identical for A/A and cross-binary comparisons.
    width = 5 if action == "prove" else 3
    for index in range(0, len(plan), width):
        yield plan[index:index + width]


def capture(args, folder, scratch):
    roots = [args.baseline.resolve(), ROOT] if args.baseline else [ROOT]
    builds = []
    for index, root in enumerate(roots):
        directory = scratch / str(index)
        run_command(xcode(directory) + ["build-for-testing"], root,
                    folder / f"build-{index}.log", 1200)
        builds.append(identity(root, directory))
    machine = dict(system=platform.platform(), model=output("sysctl", "-n", "hw.model"),
                   xcode=output("xcodebuild", "-version"), conditions=conditions())
    manifest = dict(schema=1, session=str(uuid.uuid4()), action=args.action,
                    builds=builds, machine=machine)
    save(folder / "manifest.json", manifest)
    plan = schedule(args.action, [builds[0]["binary"], builds[-1]["binary"]])
    save(folder / "plan.json", plan)
    samples = []
    with (folder / "samples.ndjson").open("x") as stream:
        for i, block in enumerate(blocks(plan, args.action)):
            index = int(len(roots) == 2 and block[0]["side"] == "B")
            if conditions() != machine["conditions"]:
                raise ValueError("Power or lock state changed")
            rows = execute(roots[index], scratch / str(index), folder / f"test-{i}.log", block)
            for row in rows:
                stream.write(json.dumps(row, allow_nan=False) + "\n")
            stream.flush()
            if len(rows) != len(block) or not all(valid_sample(s, r) for s, r in zip(block, rows)):
                raise ValueError(f"Missing or invalid sample in test-{i}.log")
            samples.extend(rows)
            print(f"{len(samples)}/{len(plan)} samples verified", flush=True)
            if conditions() != machine["conditions"]:
                raise ValueError("Power or lock state changed")
    for i, root in enumerate(roots):
        if identity(root, scratch / str(i)) != builds[i]:
            raise ValueError("Build changed during capture")
    result = analyze(plan, samples)
    if args.action == "prove":
        if analyze(plan, samples[:-1])["verdict"] != "invalid":
            raise ValueError("Damaged evidence was accepted")
        result["truncatedCapture"] = "rejected"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prove", "compare"])
    parser.add_argument("--baseline", type=Path, help="existing compatible checkout for compare")
    parser.add_argument("--output", type=Path, required=True, help="fresh private results directory")
    args = parser.parse_args()
    if os.environ.get("CI"):
        parser.error("wall-clock profiling is local only")
    if args.baseline and args.baseline.resolve() == ROOT:
        parser.error("use prove for same-build calibration")
    if bool(args.baseline) != (args.action == "compare"):
        parser.error("--baseline is required only for compare")
    folder = args.output.resolve()
    folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    try:
        with tempfile.TemporaryDirectory(prefix="pe-p08-") as work:
            result = capture(args, folder, Path(work))
    except (ValueError, OSError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        result = dict(verdict="invalid", reason=str(exc) or "Interrupted")
    report(folder, result)
    return 0 if result["verdict"] == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
