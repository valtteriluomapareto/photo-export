"""Offline checks for local Instruments diagnostics."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch, Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "perf"))
import local_trace as trace
import collect_export_measurements as collector

TOC = """<trace-toc><run number="1"><info><target><process type="attached" pid="31"/></target>
<summary><template-name>Time Profiler</template-name>
<start-date>2026-01-03T11:00:00.000+02:00</start-date>
<end-date>2026-01-03T11:00:03.000+02:00</end-date>
<end-reason>Time limit reached</end-reason></summary></info>
<data><table schema="time-profile"/></data></run></trace-toc>"""
SAMPLES = """<trace-query-result><node><schema name="time-profile"/>
<row><sample-time>300000000</sample-time><process id="1"><pid>31</pid></process></row>
<row><sample-time>450000000</sample-time><process ref="1"/></row>
<row><sample-time>600000000</sample-time><process id="2"><pid>32</pid></process></row>
</node></trace-query-result>"""


class LocalTraceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.toc = self.root / "toc.xml"
        self.toc.write_text(TOC)
        self.samples = self.root / "samples.xml"
        self.samples.write_text(SAMPLES)
        self.app = self.root / "Photo Export.app"
        self.binary = self.app / "Contents/MacOS/Photo Export"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_text("test")
        self.binary.chmod(0o700)

    def test_require_known_unlocked_user_and_local_session(self):
        user = {"kCGSSessionOnConsoleKey": True, "kCGSSessionUserIDKey": os.getuid()}
        with patch.dict(os.environ, {}, clear=True):
            for rows in [[], [{}], [dict(user, CGSSessionScreenIsLocked=True)],
                         [dict(user, kCGSSessionUserIDKey=-1)], [user, user]]:
                with self.assertRaises(ValueError):
                    trace.require_unlocked(rows)
            trace.require_unlocked([user])
            os.environ["CI"] = "true"
            with self.assertRaises(ValueError):
                trace.require_unlocked([user])

    def test_preflight_checks_bundle_and_template(self):
        info = {"CFBundleExecutable": "Photo Export", "CFBundleIdentifier": "wrong"}
        plist = self.app / "Contents/Info.plist"
        with patch.object(trace, "check_session"), patch.object(trace.subprocess, "check_output",
                                                                 return_value="Time Profiler\n"):
            plist.write_bytes(plistlib.dumps(info))
            with self.assertRaises(ValueError):
                trace.prepare(self.app, "Time Profiler")
            info.update(CFBundleIdentifier="com.valtteriluoma.photo-export")
            plist.write_bytes(plistlib.dumps(info))
            with self.assertRaises(ValueError):
                trace.prepare(self.app, "SwiftUI")
            self.assertEqual(trace.prepare(self.app, "Time Profiler"), self.binary.resolve())

    def test_check_pid_before_attaching(self):
        with patch.object(trace.subprocess, "check_output", return_value="/other/process\n"):
            with self.assertRaises(ValueError):
                trace.verify_pid(31, self.binary)

    def test_extract_target_samples_only(self):
        self.assertEqual(trace.target_samples(self.samples, 31), 2)
        for text in ["<bad", "<empty/>", SAMPLES.replace(">31<", ">32<")]:
            self.samples.write_text(text)
            with self.assertRaises(ValueError):
                trace.target_samples(self.samples, 31)

    def test_require_matching_trace_and_manual_completion_timestamp(self):
        stamp = "2026-01-03 11:00:01.001234+0200"
        self.assertEqual(trace.inventory(self.toc, 31, "Time Profiler", [stamp]), ["time-profile"])
        for text in [TOC.replace('"31"', '"32"'), TOC.replace("attached", "launched"),
                     TOC.replace("Time Profiler", "Other"), TOC.replace("time-profile", "other"),
                     TOC.replace("Time limit reached", "Failed"), "malformed"]:
            self.toc.write_text(text)
            with self.assertRaises(ValueError):
                trace.inventory(self.toc, 31, "Time Profiler", [stamp])
        self.toc.write_text(TOC)
        for values in [[], ["bad"], [stamp.replace("11:00", "12:00")]]:
            with self.assertRaises(ValueError):
                trace.inventory(self.toc, 31, "Time Profiler", values)

    def test_recording_expiry_without_work_and_slow_export(self):
        for status, stamps in [(1, {"run": ["stamp"]}), (None, {}), (0, {}), (0, {"run": []})]:
            with self.assertRaises(ValueError):
                trace.check_recording(status, -1, stamps)
        trace.check_recording(0, -1, {"run": ["stamp"]})

    def test_trace_command_cannot_launch_and_exits_on_early_failure_or_timeout(self):
        for early in [False, True]:
            observer = Mock()
            observer.poll.return_value = None
            child = Mock()
            child.poll.return_value = 1 if early else None
            with patch.object(trace.subprocess, "Popen", side_effect=[observer, child]) as popen, \
                 patch.object(trace.time, "monotonic", side_effect=[0, 1000, 1001]), \
                 self.assertRaises(ValueError):
                trace.start(self.root, 31, "Time Profiler", 30)
            cmd = popen.call_args_list[-1].args[0]
            self.assertEqual(cmd[-2:], ["--attach", "31"])
            self.assertNotIn("--launch", cmd)
            observer.terminate.assert_called_once()
            if not early:
                child.terminate.assert_called_once()

    def test_trace_is_never_suitable_for_throughput_comparison(self):
        row = dict(automatic=False, eligible=True, heicConversion=True, cacheState="warm",
                   assetsPerSecond=1, assets=60, stagingFraction=None, stalls=None, comparisonSuitable=True)
        result = collector.save_report(self.root, collector.Capture("session"), "local", 1,
                                       {"traceTemplate": "Time Profiler"}, rows=[row])
        self.assertFalse(result["runs"][0]["comparisonSuitable"])
        self.assertIn("diagnostic", (self.root / "summary.md").read_text().lower())
