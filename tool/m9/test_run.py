"""覆盖会造成假通过的归档判定边界，不模拟真实设备验收。"""

import copy
from argparse import Namespace
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from run import parse_args, parse_marker, run_case, validate_evidence


class EvidenceTest(unittest.TestCase):
    def setUp(self):
        self.evidence = {
            "READY": [{"layer": "system-integration", "platform": "ios", "phase": "playing", "mode": "system-competition"}],
            "RESULT": [{
                "layer": "system-integration", "platform": "ios", "phase": "playing", "passed": True,
                "mode": "system-competition", "error": "audioInterrupted",
                "outcome": "failed", "terminalCount": 1, "recoveryPositionUs": 300000,
                "states": ["buffering", "playing", "failed"],
                "preInterruptionState": "playing",
                "nativeEvents": [
                    {"type": 1, "uptimeMs": 101, "injected": False},
                    {"type": 0, "uptimeMs": 200, "injected": False},
                ],
            }],
            "HELPER_ACQUIRING": [{"uptimeMs": 100}],
            "HELPER_ACQUIRED": [{"uptimeMs": 102}],
            "HELPER_RELEASED": [{"uptimeMs": 201}],
        }

    def errors(self, evidence=None, exit_code=0, failure=None):
        return validate_evidence("ios", "playing", None,
                                 self.evidence if evidence is None else evidence,
                                 exit_code, failure)

    def test_system_integration_defaults_to_one_representative_state(self):
        args = ["--platform", "ios", "--device", "unused", "--helper-app", "/unused.app"]
        self.assertEqual(parse_args(args).phase, "playing")
        self.assertEqual(parse_args(args + ["--phase", "all"]).phase, "all")

    def test_handling_contract_or_unlabelled_evidence_cannot_count_as_system_integration(self):
        for marker in ("READY", "RESULT"):
            for layer in (None, "handling-contract"):
                with self.subTest(marker=marker, layer=layer):
                    evidence = copy.deepcopy(self.evidence)
                    evidence[marker][0]["layer"] = layer
                    self.assertTrue(self.errors(evidence))

    def test_real_ios_evidence_passes(self):
        self.assertEqual(self.errors(), [])

    def test_simulator_competition_cannot_count_as_physical_evidence(self):
        self.evidence["RESULT"][0]["mode"] = "simulator-competition"
        self.evidence["READY"][0]["mode"] = "simulator-competition"
        self.assertTrue(self.errors())
        self.assertEqual(validate_evidence("ios", "playing", None, self.evidence, 0,
                                           simulator=True), [])
        self.evidence["RESULT"][0]["mode"] = "system-competition"
        self.assertTrue(validate_evidence("ios", "playing", None, self.evidence, 0,
                                          simulator=True))

    def test_ios_duplicate_terminal_or_incomplete_recovery_cannot_pass(self):
        for key, value in (("terminalCount", 2), ("outcome", "stopped"), ("recoveryPositionUs", 299999)):
            with self.subTest(key=key):
                evidence = copy.deepcopy(self.evidence)
                evidence["RESULT"][0][key] = value
                self.assertTrue(self.errors(evidence))

    def test_ios_ready_phase_cannot_replace_phase_at_interruption(self):
        for states in ([], ["failed"], ["playing", "buffering", "failed"]):
            with self.subTest(states=states):
                evidence = copy.deepcopy(self.evidence)
                evidence["RESULT"][0]["states"] = states
                self.assertTrue(self.errors(evidence))
        self.evidence["RESULT"][0]["preInterruptionState"] = "buffering"
        self.assertTrue(self.errors())

    def test_log_prefix_is_allowed_but_invalid_json_is_rejected(self):
        self.assertEqual(parse_marker('flutter: M9_READY {"phase":"playing"}\n'),
                         ("READY", {"phase": "playing"}))
        self.assertIsNone(parse_marker("normal Flutter build output"))
        with self.assertRaises(ValueError):
            parse_marker("M9_RESULT passed")

    def test_each_required_marker_must_occur_exactly_once(self):
        for marker in ("READY", "RESULT", "HELPER_ACQUIRING", "HELPER_ACQUIRED", "HELPER_RELEASED"):
            for count in (0, 2):
                with self.subTest(marker=marker, count=count):
                    evidence = copy.deepcopy(self.evidence)
                    evidence[marker] *= count
                    self.assertTrue(self.errors(evidence))

    def test_driver_failure_timeout_and_helper_error_cannot_pass(self):
        self.assertTrue(self.errors(exit_code=1))
        self.assertTrue(self.errors(failure="本轮超过 240 秒"))
        self.evidence["HELPER_ERROR"] = [{"message": "activation failed"}]
        self.assertTrue(self.errors())

    def test_other_phase_failed_report_and_wrong_mode_cannot_pass(self):
        for key, value in (("phase", "paused"), ("passed", False), ("mode", "injected")):
            with self.subTest(key=key):
                evidence = copy.deepcopy(self.evidence)
                evidence["RESULT"][0][key] = value
                self.assertTrue(self.errors(evidence))

    def test_suspended_injected_or_unrelated_interruption_cannot_pass(self):
        for key, value in (("wasSuspended", True), ("injected", True), ("uptimeMs", 99)):
            with self.subTest(key=key):
                evidence = copy.deepcopy(self.evidence)
                evidence["RESULT"][0]["nativeEvents"][0][key] = value
                self.assertTrue(self.errors(evidence))

    def test_missing_interruption_end_cannot_pass(self):
        self.evidence["RESULT"][0]["nativeEvents"].pop()
        self.assertTrue(self.errors())

    def test_ios_helper_and_interruption_timestamps_must_be_ordered(self):
        for marker, timestamp in (("HELPER_ACQUIRED", 99), ("HELPER_RELEASED", 101)):
            with self.subTest(marker=marker):
                evidence = copy.deepcopy(self.evidence)
                evidence[marker][0]["uptimeMs"] = timestamp
                self.assertTrue(self.errors(evidence))
        self.evidence["RESULT"][0]["nativeEvents"][0]["uptimeMs"] = 201
        self.assertTrue(self.errors())

    def test_ios_duplicate_begin_or_end_cannot_pass(self):
        for index in (0, 1):
            with self.subTest(duplicate_event=index):
                evidence = copy.deepcopy(self.evidence)
                events = evidence["RESULT"][0]["nativeEvents"]
                events.append(copy.deepcopy(events[index]))
                self.assertTrue(self.errors(evidence))

    def test_android_requires_real_loss_then_gain(self):
        loss = {"focusChange": -2, "source": "system", "elapsedRealtimeMs": 100}
        gain = {"focusChange": 1, "source": "system", "elapsedRealtimeMs": 200}
        report = {"layer": "system-integration", "platform": "android", "phase": "playing", "focus": "transient",
                  "mode": "system-focus", "passed": True, "loss": loss, "gain": gain,
                  "focusLossWindowVerified": True,
                  "nativeEvents": [loss, gain], "device": {"focusRequestResult": 1},
                  "oldOutcome": "stopped", "terminalCount": 1, "recoveryPositionUs": 300000}
        evidence = {"READY": [{"layer": "system-integration", "platform": "android", "phase": "playing", "focus": "transient"}],
                    "RESULT": [report]}
        self.assertEqual(validate_evidence("android", "playing", "transient", evidence, 0), [])
        gain["elapsedRealtimeMs"] = 99
        self.assertTrue(validate_evidence("android", "playing", "transient", evidence, 0))
        gain["elapsedRealtimeMs"] = 200
        loss["source"] = "injected"
        self.assertTrue(validate_evidence("android", "playing", "transient", evidence, 0))

    def test_android_pause_after_focus_recovery_cannot_pass(self):
        loss = {"focusChange": -2, "source": "system", "elapsedRealtimeMs": 100}
        gain = {"focusChange": 1, "source": "system", "elapsedRealtimeMs": 200}
        report = {"layer": "system-integration", "platform": "android", "phase": "playing", "focus": "transient",
                  "mode": "system-focus", "passed": True, "loss": loss, "gain": gain,
                  "nativeEvents": [loss, gain], "device": {"focusRequestResult": 1},
                  "oldOutcome": "stopped", "terminalCount": 1, "recoveryPositionUs": 300000}
        evidence = {"READY": [{"layer": "system-integration", "platform": "android", "phase": "playing", "focus": "transient"}],
                    "RESULT": [report]}
        for verified in (None, False):
            with self.subTest(verified=verified):
                report["focusLossWindowVerified"] = verified
                self.assertTrue(validate_evidence("android", "playing", "transient", evidence, 0))
        report["focusLossWindowVerified"] = True
        self.assertEqual(validate_evidence("android", "playing", "transient", evidence, 0), [])

    def test_android_permanent_loss_requires_explicit_recovery(self):
        loss = {"focusChange": -1, "source": "system", "elapsedRealtimeMs": 100}
        report = {"layer": "system-integration", "platform": "android", "phase": "paused", "focus": "permanent",
                  "mode": "system-focus", "passed": True, "loss": loss,
                  "nativeEvents": [loss], "device": {"focusRequestResult": 1},
                  "oldOutcome": "stopped", "terminalCount": 1, "recoveryPositionUs": 300000}
        evidence = {"READY": [{"layer": "system-integration", "platform": "android", "phase": "paused", "focus": "permanent"}],
                    "RESULT": [report]}
        self.assertTrue(validate_evidence("android", "paused", "permanent", evidence, 0))
        report["explicitRecovery"] = {"focusRequestResult": 1}
        self.assertEqual(validate_evidence("android", "paused", "permanent", evidence, 0), [])

    @unittest.skipUnless(os.name == "posix", "工具使用 POSIX 进程组")
    def test_contract_ready_does_not_launch_system_helper(self):
        with tempfile.TemporaryDirectory(prefix="m9-layer-") as directory:
            output = Path(directory)
            flutter = output / "fake-flutter"
            ready = json.dumps({"platform": "ios", "phase": "playing",
                                "mode": "system-competition", "layer": "handling-contract"})
            flutter.write_text("#!/bin/sh\nprintf '%s\\n' 'M9_READY " + ready + "'\nexec /bin/sleep 60\n")
            flutter.chmod(0o755)
            args = Namespace(platform="ios", device="unused-device", flutter=str(flutter), timeout=2)
            result = run_case(args, "playing", None, output)
            self.assertFalse(result["passed"])
            self.assertTrue(any("不是系统通知接入层" in error for error in result["errors"]))
            self.assertFalse((output / "playing" / "helper.log").exists())

    @unittest.skipUnless(os.name == "posix", "工具使用 POSIX 进程组")
    def test_missing_build_product_rejects_stale_application(self):
        with tempfile.TemporaryDirectory(prefix="m9-stale-build-") as directory:
            output = Path(directory)
            flutter = output / "fake-flutter"
            flutter.write_text(
                "#!/bin/sh\n"
                "printf '%s\\n' 'Build succeeded but the expected app at /missing/Runner.app not found'\n"
                "exec /bin/sleep 60\n"
            )
            flutter.chmod(0o755)
            args = Namespace(platform="ios", device="unused-device", flutter=str(flutter), timeout=2)
            result = run_case(args, "playing", None, output)
            self.assertFalse(result["passed"])
            self.assertTrue(any("构建产物路径异常" in error for error in result["errors"]))
            self.assertNotIn("READY", result["evidence"])
            self.assertFalse((output / "playing" / "helper.log").exists())

    @unittest.skipUnless(os.name == "posix", "真机工具使用 POSIX 进程组")
    def test_cleanup_permission_error_still_archives_failed_case(self):
        with tempfile.TemporaryDirectory(prefix="m9-cleanup-") as directory:
            output = Path(directory)
            flutter = output / "fake-flutter"
            flutter.write_text("#!/bin/sh\nprintf 'DRIVER_FAILED\\n'\nexit 1\n")
            flutter.chmod(0o755)
            args = Namespace(platform="ios", device="unused-device", flutter=str(flutter), timeout=2)
            with patch("run.stop_process", side_effect=PermissionError("cleanup denied")):
                result = run_case(args, "playing", None, output)
            self.assertFalse(result["passed"])
            self.assertEqual(result["flutterExitCode"], 1)
            self.assertTrue(any("flutter 进程清理失败" in error for error in result["errors"]))
            self.assertEqual(json.loads((output / "playing" / "result.json").read_text()), result)
            self.assertIn("DRIVER_FAILED", (output / "playing" / "flutter.log").read_text())

    @unittest.skipUnless(os.name == "posix", "真机工具使用 POSIX 进程组")
    def test_timeout_archives_failure_and_terminates_real_driver_process(self):
        with tempfile.TemporaryDirectory(prefix="m9-timeout-") as directory:
            output = Path(directory)
            flutter = output / "fake-flutter"
            # shell 直接 exec，隔离 Python/Xcode 解释器冷启动耗时，只验证清理行为。
            flutter.write_text(
                "#!/bin/sh\n"
                "printf 'FAKE_FLUTTER_PID %s\\n' \"$$\"\n"
                "printf 'SIGNING_CONFIG %s\\n' \"$XCODE_XCCONFIG_FILE\"\n"
                "exec /bin/sleep 60\n"
            )
            flutter.chmod(0o755)
            # macOS 对新脚本的启动检查实测可接近 0.5 秒；与进程清理验证留出区分。
            args = Namespace(platform="ios", device="unused-device", flutter=str(flutter), timeout=2,
                             team="ABC1234DEF")
            original_signing = os.environ.get("XCODE_XCCONFIG_FILE")
            started = time.monotonic()
            result = run_case(args, "playing", None, output)
            self.assertLess(time.monotonic() - started, 5)
            self.assertFalse(result["passed"])
            self.assertTrue(any("超过 2 秒" in error for error in result["errors"]))
            archived = json.loads((output / "playing" / "result.json").read_text())
            self.assertEqual(archived, result)
            log = (output / "playing" / "flutter.log").read_text()
            signing = output / "playing" / "signing.xcconfig"
            self.assertIn(f"SIGNING_CONFIG {signing.resolve()}", log)
            self.assertIn("DEVELOPMENT_TEAM = ABC1234DEF", signing.read_text())
            self.assertEqual(os.environ.get("XCODE_XCCONFIG_FILE"), original_signing)
            pids = [int(line.split()[1]) for line in log.splitlines()
                    if line.startswith("FAKE_FLUTTER_PID ")]
            self.assertEqual(len(pids), 1, "外部驱动应实际启动并留下原始日志")
            with self.assertRaises(ProcessLookupError):
                os.kill(pids[0], 0)


if __name__ == "__main__":
    unittest.main()
