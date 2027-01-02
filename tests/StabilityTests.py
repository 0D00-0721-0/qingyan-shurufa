"""Test the reporting logic with synthetic evidence, never an installed input method."""
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_stability as runner
import stability_report as report


class StabilityTests(unittest.TestCase):
    def setUp(self):
        self.ref = json.loads(report.BASELINE.read_text())
        # Adding an actual open issue must not make the runner's own unit tests fail.
        self.issues = {key: dict(id=key, title="模拟问题", priority="P1", observed="old",
                                 steps="模拟复现", fixedIn="fixed", test="tests/StabilityTests.py",
                                 checks=[key + " A", key + " B"])
                       for key in ("QT-002", "QT-005", "QT-008", "QT-010")}
        self.ref["issues"] = dict.fromkeys(self.issues, "fixed")
        self.current = copy.deepcopy(self.ref)
        self.logs = "\n".join("PASS: " + title for row in self.issues.values() for title in row["checks"])
        self.result = dict(failures=[], incomplete=[], review=[])

    def compare(self):
        report.compare(self.current, self.ref, self.issues, self.logs, self.result)
        return runner.status(self.result)[1]

    def test_reference_is_complete(self):
        original = json.loads(report.BASELINE.read_text())
        report.validate_snapshot(original)
        self.assertTrue(set(original["issues"]) <= set(report.load_issues()))
        self.assertEqual(self.ref["benchmark"]["corpusSHA256"],
                         hashlib.sha256(report.input_quality.CORPUS.read_bytes()).hexdigest())
        self.assertEqual(self.compare(), 0)
        self.assertFalse(self.result["issues"]["未验证"])

    def test_lost_first_choice_is_visible_even_at_equal_totals(self):
        groups = self.current["benchmark"]["ranks"]
        values = list(groups["sentence"])
        hit, miss = values.index("1"), values.index("0")
        values[hit], values[miss] = values[miss], values[hit]
        groups["sentence"] = "".join(values)
        self.assertEqual(self.compare(), 3)
        scores = self.result["quality"]["sentence"]
        self.assertEqual(scores["lost"], [hit + 1])
        self.assertEqual(scores["gained"], [miss + 1])
        self.assertEqual(scores["before"], scores["top1"])

    def test_different_assets_disable_comparison(self):
        for key in ("modelSHA256", "corpusSHA256", "fixtureSHA256"):
            with self.subTest(key=key):
                self.current = copy.deepcopy(self.ref)
                self.current["benchmark"][key] = "0" * 64
                self.assertEqual(self.compare(), 2)
                self.assertNotIn("quality", self.result)
                self.assertNotIn("performanceComparable", self.result)

    def test_hardware_mismatch_does_not_hide_quality(self):
        self.current["benchmark"]["machine"] = "other"
        self.assertEqual(self.compare(), 2)
        self.assertIn("quality", self.result)
        self.assertNotIn("performanceComparable", self.result)

    def test_offscreen_noise_and_regression(self):
        self.current["benchmark"]["p95MS"]["typing"] += 0.01
        self.assertEqual(self.compare(), 0)
        self.current["benchmark"]["p95MS"]["typing"] *= 2
        self.current["benchmark"]["rssDeltaKB"] = 70000
        self.assertEqual(self.compare(), 3)
        self.assertEqual(len(self.result["review"]), 2)

    def test_missing_or_duplicate_test_evidence_cannot_pass(self):
        self.logs = self.logs.replace(self.issues["QT-005"]["checks"][0], "unrelated")
        self.assertEqual(self.compare(), 2)
        self.assertEqual(self.result["issues"]["未验证"], ["QT-005"])
        self.assertFalse(self.result["issues"]["复发"])
        line = "PASS: 151 candidate placement and interaction checks\n"
        self.assertNotIn("候选窗", report.count_suites(line * 2, ""))

    def test_regression_grouped_by_cause(self):
        for label in self.issues["QT-005"]["checks"]:
            self.logs += "\nFAIL: " + label
        self.assertEqual(self.compare(), 1)
        self.assertEqual(self.result["issues"]["关联测试失败"], ["QT-005"])
        self.assertEqual(self.result["issues"]["复发"], [])

    def test_swift_error_identifies_related_test(self):
        self.logs += '\nFatal error: SettingsError.invalid("FAIL: QT-005 A")'
        self.assertEqual(self.compare(), 1)
        self.assertEqual(self.result["issues"]["关联测试失败"], ["QT-005"])

    def test_issue_lifecycle_and_removed_ids(self):
        self.issues["QT-005"]["fixedIn"] = None
        self.ref["issues"]["QT-002"] = "open"
        del self.ref["issues"]["QT-010"]
        del self.issues["QT-008"]
        self.assertEqual(self.compare(), 1)
        changes = self.result["issues"]
        self.assertEqual(changes["新修复"], ["QT-002"])
        self.assertEqual(changes["复发"], ["QT-005"])
        self.assertEqual(changes["仍未解决"], ["QT-005"])
        self.assertEqual(changes["新增记录"], ["QT-010"])
        self.assertIn("QT-008", self.result["incomplete"][0])

    def test_duplicate_ids_and_damaged_ranks_rejected(self):
        self.current["benchmark"]["ranks"]["typo"] = "x" * 1000
        with self.assertRaises(ValueError):
            report.validate_snapshot(self.current)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "issues.json"
            path.write_text(json.dumps([self.issues["QT-005"]] * 2))
            with self.assertRaises(ValueError):
                report.load_issues(path)

    def test_broken_benchmark_or_interruption_preserves_finished_checks(self):
        for error, code in ((ValueError("invalid"), 1), (KeyboardInterrupt(), 2)):
            with self.subTest(error=error), tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
                directory = Path(temp)
                def interrupted(directory, ref, current, result, evidence):
                    evidence["suite"] = self.logs + "\nPASS: 151 candidate placement and interaction checks"
                    raise error
                with patch.object(runner, "collect", side_effect=interrupted):
                    self.assertEqual(runner.check(directory, self.ref, self.issues), code)
                output = json.loads((directory / "report.json").read_text())
                self.assertEqual(output["current"]["suites"], {"候选窗": 151})
                self.assertFalse(output["issues"]["未验证"])
                self.assertNotIn("quality", output)
                self.assertFalse((directory / "snapshot.json").exists())

    def test_benchmark_rejects_corrupt_counters_and_nonfinite_timings(self):
        for name, value in (("verifiedCommits", 0), ("cycles", 1), ("peakFootprintKB", float("nan"))):
            with self.subTest(field=name), self.assertRaises(ValueError):
                report.validate_benchmark(dict(self.ref["benchmark"], **{name: value}))

    def test_complete_run_keeps_profiles_separate_and_writes_snapshot(self):
        calls = []
        def stage(directory, name, args, env, result):
            calls.append(name)
            self.assertEqual(runner.MODEL in env, name in ("wanxiang", "benchmark"))
            self.assertEqual(env[runner.REQUIRE], "1")
            lines = [f'PASS: {self.ref["suites"][key]} {label}' for key, label in report.SUITES.items()
                     if (name == "wanxiang") == (key == "雾凇加万象")]
            if name == "suite":
                lines.extend([self.logs, "PASS: input source identity, settings bundle, and update isolation"])
            return "\n".join(lines), True

        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            directory = Path(temp)
            sha = self.ref["benchmark"]["modelSHA256"]
            with patch.dict(os.environ, {runner.MODEL: "from parent"}), \
                    patch.object(runner, "fixtures", return_value=(directory, (directory / "test.gram", sha))), \
                    patch.object(runner, "file_digest", return_value="stable"), \
                    patch.object(runner, "check_bundle_identity", return_value={"workingTreeClean": False}), \
                    patch.object(runner, "machine", return_value="test"), \
                    patch.object(runner, "run_stage", side_effect=stage), \
                    patch.object(runner.input_quality, "read_report", return_value={"modelSHA256": sha}), \
                    patch.object(runner, "benchmark", return_value=self.ref["benchmark"]):
                self.assertEqual(runner.check(directory, self.ref, self.issues), 0)
            self.assertEqual(calls, ["build", "suite", "wanxiang", "benchmark"])
            snapshot = json.loads((directory / "snapshot.json").read_text())
            report.validate_snapshot(snapshot)
            self.assertFalse(snapshot["workingTreeClean"])
            self.assertEqual(snapshot["suites"], self.ref["suites"])

    def test_missing_or_wrong_model_cannot_enable_model_checks(self):
        with tempfile.TemporaryDirectory() as temp:
            package = Path(temp)
            (package / "rime_ice.schema.yaml").touch()
            model = package / "test.gram"
            env = {runner.ICE: temp, runner.MODEL: str(model)}
            for content in (None, b"changed"):
                if content:
                    model.write_bytes(content)
                gaps = []
                self.assertEqual(runner.fixtures(env, self.ref, gaps), (package, None))
                self.assertTrue(gaps)

    def test_suite_cannot_count_a_model_run_twice(self):
        line = "PASS: 143 Rime Ice engine integration checks; tests only"
        self.assertEqual(report.count_suites("", line), {"雾凇加万象": 143})
        self.assertEqual(report.count_suites(line, ""), {"雾凇": 143})

    def test_failures_generate_reports_and_never_reuse_old_build(self):
        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            directory = Path(temp)
            with patch.dict(os.environ, {runner.ICE: temp}), patch.object(
                    runner, "run_stage", return_value=("", False)) as run:
                def fail(directory, name, args, env, result):
                    result["failures"].append("build failed")
                    return "", False
                run.side_effect = fail
                self.assertEqual(runner.check(directory, self.ref, self.issues), 1)
                run.assert_called_once()
            output = json.loads((directory / "report.json").read_text())
            self.assertFalse(output["current"]["suites"])
            self.assertIn("未验证", (directory / "report.md").read_text())
            self.assertFalse((directory / "snapshot.json").exists())

    def test_stage_handles_skip_failure_and_separate_logs(self):
        with tempfile.TemporaryDirectory() as temp, redirect_stdout(io.StringIO()):
            result = dict(stages={}, failures=[], incomplete=[], review=[])
            def stage(code):
                return runner.run_stage(Path(temp), "trial", [sys.executable, "-c", code], os.environ, result)
            stage("print('SKIP: not tested')")
            self.assertEqual(runner.status(result)[1], 2)
            _, ok = stage("import sys; print('FAIL: sample', file=sys.stderr)")
            self.assertFalse(ok)
            self.assertEqual(runner.status(result)[1], 1)
            _, ok = stage("raise SystemExit(4)")
            self.assertFalse(ok)
            self.assertEqual(result["stages"]["trial"], 4)


if __name__ == "__main__":
    unittest.main()
