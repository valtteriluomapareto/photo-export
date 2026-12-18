"""Private, local Instruments diagnostics. Only attach to a verified ready PID."""
import datetime
import os
from pathlib import Path
import plistlib
import subprocess
import time
import uuid
import xml.etree.ElementTree as ET

TEMPLATES = ("Time Profiler", "SwiftUI", "Animation Hitches", "Allocations")


def require_unlocked(rows):
    users = [row for row in rows if row.get("kCGSSessionOnConsoleKey") is True]
    if (os.environ.get("CI") or len(users) != 1
            or users[0].get("kCGSSessionUserIDKey") != os.getuid()
            or users[0].get("CGSSessionScreenIsLocked", False) is not False):
        raise ValueError("Requires a known, unlocked local desktop outside CI.")


def check_session():
    raw = subprocess.check_output(["/usr/sbin/ioreg", "-a", "-l", "-w0", "-d1"], timeout=10)
    require_unlocked(plistlib.loads(raw).get("IOConsoleUsers", []))


def prepare(app, template):
    check_session()
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    binary = app / "Contents/MacOS/Photo Export"
    if (info.get("CFBundleIdentifier") != "com.valtteriluoma.photo-export"
            or info.get("CFBundleExecutable") != binary.name or not binary.is_file()
            or binary.is_symlink() or not os.access(binary, os.X_OK)):
        raise ValueError("Expected the Photo Export app bundle and executable.")
    if template:
        names = subprocess.check_output(["xcrun", "xctrace", "list", "templates"], text=True, timeout=60)
        if template not in names.splitlines():
            raise ValueError("Requested template unavailable in the selected Xcode.")
    return binary.resolve()


def verify_pid(pid, binary):
    actual = subprocess.check_output(["/bin/ps", "-ww", "-p", str(pid), "-o", "comm="],
                                     text=True, timeout=5).strip()
    if not actual.startswith("/") or Path(actual).resolve() != binary:
        raise ValueError("The ready process does not match the supplied executable.")


def stop_child(child):
    if child is None:
        return
    if child.poll() is None:
        child.terminate()
    try:
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait()


def start(folder, pid, template, seconds):
    name = "com.valtteriluoma.photo-export.trace." + str(uuid.uuid4())
    observer = subprocess.Popen(["/usr/bin/notifyutil", "-1", name], stdout=subprocess.DEVNULL)
    child = None
    try:
        with (folder / "record.log").open("a") as log:
            child = subprocess.Popen(
                ["xcrun", "xctrace", "record", "--template", template, "--output", str(folder / "export.trace"),
                 "--time-limit", f"{seconds}s", "--notify-tracing-started", name, "--attach", str(pid)],
                stdout=log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 45
        while observer.poll() is None and child.poll() is None and time.monotonic() < deadline:
            time.sleep(0.1)
        if observer.poll() != 0 or child.poll() is not None:
            raise ValueError("Instruments did not confirm recording. Inspect record.log.")
        return child
    except BaseException:
        stop_child(child)
        raise
    finally:
        stop_child(observer)


def check_recording(status, deadline, stamps):
    # A NAS export can continue after the trace has closed. Keep its numeric
    # collector alive only if a manual run has started and delivered work.
    if status or (time.monotonic() > deadline and (status is None or not any(stamps.values()))):
        raise ValueError("Recording failed or ended without manual activity.")
    if status == 0 and not stamps:
        raise ValueError("Recording ended before the manual export.")


def inventory(path, pid, template, completions):
    try:
        runs = ET.parse(path).findall("./run")
        if len(runs) != 1 or runs[0].get("number") != "1":
            raise ValueError("Expected one trace run.")
        run = runs[0]
        target = run.find("info/target/process")
        summary = run.find("info/summary")
        if (target is None or target.get("type") != "attached" or target.get("pid") != str(pid)
                or summary is None or summary.findtext("template-name") != template
                or summary.findtext("end-reason") != "Time limit reached"):
            raise ValueError("Wrong target, template or recording termination.")
        start = datetime.datetime.fromisoformat(summary.findtext("start-date") or "")
        end = datetime.datetime.fromisoformat(summary.findtext("end-date") or "")
        if not any(start <= datetime.datetime.strptime(value, "%Y-%m-%d %H:%M:%S.%f%z") <= end
                   for value in completions):
            raise ValueError("No verified manual completion within the trace.")
        schemas = sorted({t.get("schema") for t in run.findall("data/table") if t.get("schema")})
        if not schemas or (template == "Time Profiler" and "time-profile" not in schemas):
            raise ValueError("Requested trace tables unavailable.")
        return schemas
    except (ET.ParseError, TypeError) as error:
        raise ValueError("Invalid trace inventory.") from error


def target_samples(path, pid):
    matches = 0
    references = set()
    try:
        for _, element in ET.iterparse(path):
            if element.tag == "process" and element.findtext("pid") == str(pid) and element.get("id"):
                references.add(element.get("id"))
            if element.tag == "row":
                process = element.find("process")
                if (process is not None and element.find("sample-time") is not None
                        and (process.get("ref") in references or process.get("id") in references)):
                    matches += 1
                element.clear()
    except ET.ParseError as error:
        raise ValueError("Malformed sample table.") from error
    if not matches:
        raise ValueError("No samples for the verified PID.")
    return matches


def extract(folder, pid, template, completions):
    def export(name, *query):
        output = folder / name
        with (folder / "record.log").open("a") as log:
            subprocess.run(["xcrun", "xctrace", "export", "--input", str(folder / "export.trace"),
                            *query, "--output", str(output)], stdout=log, stderr=subprocess.STDOUT,
                           check=True, timeout=180)
        return output

    schemas = inventory(export("toc.xml", "--toc"), pid, template, completions)
    samples = None
    if template == "Time Profiler":
        query = '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'
        samples = target_samples(export("samples.xml", "--xpath", query), pid)
    return dict(traceTables=schemas, targetTimeSamples=samples, frameTimes=None, manualOverlap=True)
