#!/usr/bin/env python3
"""验证系统中断通知接入；默认代表性 playing 状态，完整处理矩阵由注入测试覆盖。"""

import argparse
import json
import os
from pathlib import Path
import queue
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime
from zoneinfo import ZoneInfo


ROOT = Path(__file__).resolve().parents[2]
PHASES = ("playing", "paused", "buffering", "draining")
HELPER = "dev.streamaudio.interrupter"
MARKER = re.compile(r"\bM9_(READY|RESULT|HELPER_[A-Z_]+)\s+")


def parse_marker(line):
    """允许 Flutter/devicectl 日志前缀，结构化标记本身必须是 JSON 对象。"""
    match = MARKER.search(line)
    if not match:
        return None
    try:
        value = json.loads(line[match.end():].strip())
    except json.JSONDecodeError as error:
        raise ValueError(f"无效的 M9_{match[1]} JSON: {error}") from error
    if not isinstance(value, dict):
        raise ValueError(f"M9_{match[1]} 必须包含 JSON 对象")
    return match[1], value


def validate_evidence(platform, phase, focus, evidence, exit_code, failure=None, simulator=False):
    """只有驱动、被测 App 和实际系统事件都成功，才接受本轮通过。"""
    errors = [failure] if failure else []
    if exit_code != 0:
        errors.append(f"Flutter 退出码为 {exit_code}")
    ready = evidence.get("READY", [])
    results = evidence.get("RESULT", [])
    if len(ready) != 1:
        errors.append(f"应收到一次 READY，实际 {len(ready)} 次")
    if len(results) != 1:
        errors.append(f"应收到一次 RESULT，实际 {len(results)} 次")
    for label, entries in (("READY", ready), ("RESULT", results)):
        for entry in entries:
            if entry.get("layer") != "system-integration":
                errors.append(f"{label} 不是系统通知接入层证据")
            if entry.get("platform") != platform or entry.get("phase") != phase:
                errors.append(f"{label} 的平台或状态与本轮不符")
            if platform == "android" and entry.get("focus") != focus:
                errors.append(f"{label} 的焦点类型与本轮不符")
    if len(results) == 1 and results[0].get("passed") is not True:
        errors.append("被测 App 未报告 passed=true")
    if evidence.get("HELPER_ERROR"):
        errors.append("辅助 App 报告错误")
    if platform == "ios":
        helper_markers = ("HELPER_ACQUIRING", "HELPER_ACQUIRED", "HELPER_RELEASED")
        for marker in helper_markers:
            if len(evidence.get(marker, [])) != 1:
                errors.append(f"缺少唯一的 {marker} 系统会话证据")
        if all(len(evidence.get(marker, [])) == 1 for marker in helper_markers):
            times = [evidence[marker][0].get("uptimeMs") for marker in helper_markers]
            if not all(isinstance(value, (int, float)) for value in times) or not times[0] <= times[1] <= times[2]:
                errors.append("辅助 App 的会话取得与释放时间顺序无效")
        if len(results) == 1:
            report = results[0]
            journal = report.get("nativeEvents", [])
            began = [event for event in journal if event.get("type") == 1]
            ended = [event for event in journal if event.get("type") == 0]
            if len(began) != 1 or len(ended) != 1:
                errors.append("每轮应恰好记录一次真实系统中断开始及结束")
            if len(began) == 1 and len(ended) == 1:
                begin_time = began[0].get("uptimeMs")
                end_time = ended[0].get("uptimeMs")
                if not isinstance(begin_time, (int, float)) or not isinstance(end_time, (int, float)) or begin_time > end_time:
                    errors.append("系统中断结束早于开始，事件时间顺序无效")
            if any(event.get("injected") is not False for event in journal):
                errors.append("系统竞争测试包含注入或来源不明的事件")
            if any(event.get("wasSuspended") is True for event in journal):
                errors.append("应用挂起不能代替音频竞争中断")
            acquiring = evidence.get("HELPER_ACQUIRING", [])
            if began and len(acquiring) == 1:
                first = began[0].get("uptimeMs")
                trigger = acquiring[0].get("uptimeMs")
                if not isinstance(first, (int, float)) or not isinstance(trigger, (int, float)) or first < trigger:
                    errors.append("中断开始早于辅助 App 取得会话，不能归因于本轮竞争")
            if report.get("error") != "audioInterrupted":
                errors.append("旧流未以 audioInterrupted 结束")
            expected_mode = "simulator-competition" if simulator else "system-competition"
            if report.get("mode") != expected_mode:
                errors.append("结果不是本轮要求的竞争模式")
            states = report.get("states", [])
            failed_at = states.index("failed") if "failed" in states else -1
            if failed_at <= 0 or states[failed_at - 1] != phase:
                errors.append("中断发生前播放器不处于本轮要求的状态")
            if report.get("preInterruptionState", phase) != phase:
                errors.append("测试记录的中断前状态与本轮不符")
            if report.get("outcome") != "failed" or report.get("terminalCount") != 1:
                errors.append("旧流未单次失败终止")
            if report.get("recoveryPositionUs") != 300000:
                errors.append("新流未完成预期的 300ms 恢复播放")
    elif len(results) == 1:
        report = results[0]
        journal = report.get("nativeEvents", [])
        loss = report.get("loss", {})
        expected_loss = -2 if focus == "transient" else -1
        if report.get("mode") != "system-focus":
            errors.append("结果不是系统焦点模式")
        if not journal or any(event.get("source") != "system" for event in journal):
            errors.append("焦点回调不是原始系统事件")
        if loss.get("focusChange") != expected_loss or loss not in journal:
            errors.append("未记录本轮要求的真实失焦事件")
        if report.get("device", {}).get("focusRequestResult") != 1:
            errors.append("被测宿主未取得初始焦点")
        if focus == "transient":
            if report.get("focusLossWindowVerified") is not True:
                errors.append("未证实暂停与背压观察发生在焦点丢失期间")
            gain = report.get("gain", {})
            loss_time = loss.get("elapsedRealtimeMs")
            gain_time = gain.get("elapsedRealtimeMs")
            if gain.get("focusChange") != 1 or gain not in journal or not isinstance(loss_time, (int, float)) or not isinstance(gain_time, (int, float)) or gain_time <= loss_time:
                errors.append("未记录失焦之后的真实焦点恢复")
            if phase == "paused" and report.get("userPausePreserved") is not True:
                errors.append("焦点恢复覆盖了用户原有暂停意图")
        elif report.get("explicitRecovery", {}).get("focusRequestResult") != 1:
            errors.append("永久失焦后未显式重新取得焦点")
        if report.get("oldOutcome") != "stopped" or report.get("terminalCount") != 1:
            errors.append("旧流未按宿主策略单次终止")
        if report.get("recoveryPositionUs") != 300000:
            errors.append("新流未完成预期的 300ms 恢复播放")
    return errors


def command(args, log, timeout=60, cwd=None):
    """外部命令均使用参数数组，输出留在本次归档中。"""
    with log.open("a", encoding="utf-8") as output:
        output.write(f"$ {json.dumps([str(arg) for arg in args], ensure_ascii=False)}\n")
        output.flush()
        try:
            result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, timeout=timeout, check=False, cwd=cwd)
        except subprocess.TimeoutExpired as error:
            partial = error.stdout or ""
            if isinstance(partial, bytes):
                partial = partial.decode("utf-8", errors="replace")
            output.write(partial + f"\n命令超过 {timeout:g} 秒\n")
            raise
        output.write(result.stdout)
    if result.returncode:
        raise RuntimeError(f"命令失败 ({result.returncode})，见 {log}")
    return result.stdout


def check_device(args, log):
    if args.platform == "ios":
        if getattr(args, "simulator", False):
            data = json.loads(command(["xcrun", "simctl", "list", "devices", "--json"], log))
            for runtime, devices in data["devices"].items():
                for device in devices:
                    if device.get("udid") != args.device:
                        continue
                    if ".iOS-" not in runtime:
                        raise RuntimeError("指定设备不是 iOS 模拟器")
                    if device.get("state") != "Booted":
                        raise RuntimeError("指定 iOS 模拟器尚未启动，请先启动后重跑")
                    return {"id": args.device, "model": device.get("name"),
                            "reality": "simulated", "state": "Booted", "runtime": runtime,
                            "os": runtime.rsplit("iOS-", 1)[1].replace("-", ".")}
            raise RuntimeError("未找到指定 iOS 模拟器；--device 必须使用精确 UDID")
        with tempfile.TemporaryDirectory(prefix="m9-devices-") as directory:
            target = Path(directory) / "devices.json"
            command(["xcrun", "devicectl", "list", "devices", "--json-output", str(target)], log)
            devices = json.loads(target.read_text())["result"]["devices"]
        for device in devices:
            properties = device.get("properties", {})
            hardware = properties.get("hardware", device.get("hardwareProperties", {}))
            if args.device in (device.get("identifier"), hardware.get("udid")):
                if hardware.get("reality") != "physical":
                    raise RuntimeError("M9 系统竞争验收只接受真机，当前选择的是模拟器")
                software = properties.get("software", device.get("deviceProperties", {}))
                version = software.get("osVersionNumber")
                if isinstance(version, dict):
                    version = version.get("stringValue")
                return {"id": args.device, "model": hardware.get("marketingName"),
                        "productType": hardware.get("productType"), "reality": "physical", "os": version}
        raise RuntimeError("未找到指定 iOS 真机；请使用 devicectl 列出的 UDID")
    adb = [args.adb, "-s", args.device]
    if command(adb + ["get-state"], log).strip() != "device":
        raise RuntimeError("Android 真机尚未连接或授权")
    emulator = command(adb + ["shell", "getprop", "ro.kernel.qemu"], log).strip()
    if emulator == "1" or args.device.startswith("emulator-"):
        raise RuntimeError("M9 系统焦点验收只接受真机，当前选择的是模拟器")
    return {"id": args.device,
            "model": command(adb + ["shell", "getprop", "ro.product.model"], log).strip(),
            "os": command(adb + ["shell", "getprop", "ro.build.version.release"], log).strip(),
            "sdk": command(adb + ["shell", "getprop", "ro.build.version.sdk"], log).strip()}


def stop_process(process):
    """只清理本次创建的进程组；devicectl 会将终止信号转发给辅助 App。"""
    if process is None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=3)
        # Flutter 父进程退出后，仍可能有继承其进程组的驱动子进程。
        os.killpg(process.pid, signal.SIGKILL)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=3)
    except ProcessLookupError:
        pass


def run_case(args, phase, focus, output):
    name = phase if args.platform == "ios" else f"{phase}-{focus}"
    directory = output / name
    directory.mkdir()
    messages = queue.Queue()
    evidence = {}
    processes = {}
    threads = []
    logs = {}
    failure = None
    exit_code = None
    started = time.monotonic()
    deadline = started + args.timeout

    def start(source, argv):
        logs[source] = (directory / f"{source}.log").open("w", encoding="utf-8")
        logs[source].write(f"$ {json.dumps(argv, ensure_ascii=False)}\n")
        logs[source].flush()
        process_env = None
        if source == "flutter" and args.platform == "ios" and getattr(args, "team", None):
            # 仅覆盖本轮 Flutter 子进程，避免自动选择其他团队的证书。
            signing = directory / "signing.xcconfig"
            signing.write_text(
                f"DEVELOPMENT_TEAM = {args.team}\n"
                "CODE_SIGN_STYLE = Automatic\n"
                "CODE_SIGN_IDENTITY = Apple Development\n"
            )
            process_env = os.environ.copy()
            process_env["XCODE_XCCONFIG_FILE"] = str(signing.resolve())
        process = subprocess.Popen(argv, cwd=ROOT / "example", stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, bufsize=1,
                                   start_new_session=True, env=process_env)
        processes[source] = process

        def read():
            try:
                for line in process.stdout:
                    messages.put((source, line))
            finally:
                messages.put((source, None))

        thread = threading.Thread(target=read, daemon=True)
        threads.append(thread)
        thread.start()
        return process

    drive = [args.flutter, "drive", "--debug", "-d", args.device,
             "--driver=test_driver/transport_driver.dart",
             f"--target=integration_test/{args.platform}_interruption_system_test.dart",
             f"--dart-define=M9_PHASE={phase}"]
    if args.platform == "ios":
        drive += ["--dart-define=M9_AUTOMATED=true"]
        if getattr(args, "simulator", False):
            drive += ["--dart-define=M9_SIMULATOR=true"]
    else:
        drive += [f"--dart-define=M9_FOCUS={focus}"]
    print(f"M9 开始 {args.platform}/{name}", flush=True)
    try:
        if getattr(args, "simulator", False):
            # 真机留下的产物路径会被 Flutter 提前缓存；独立进程先刷新模拟器配置。
            prepare = [args.flutter, "build", "ios", "--simulator", "--debug", "--config-only",
                       "--no-codesign", "--no-pub"]
            prepare += [value for value in drive if value.startswith(("--target=", "--dart-define="))]
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"本轮超过 {args.timeout:g} 秒")
            command(prepare, directory / "prepare.log", timeout=min(60, remaining), cwd=ROOT / "example")
        start("flutter", drive)
        flutter_eof = False
        flutter_eof_at = None
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"本轮超过 {args.timeout:g} 秒")
            try:
                source, line = messages.get(timeout=min(0.2, remaining))
            except queue.Empty:
                if flutter_eof and processes["flutter"].poll() is not None:
                    # 两条 stdout 读取线程的调度顺序可能不同；短暂排空辅助日志。
                    if "helper" in processes and not evidence.get("HELPER_RELEASED") and time.monotonic() - flutter_eof_at < 2:
                        continue
                    break
                continue
            if line is None:
                if source == "flutter":
                    flutter_eof = True
                    flutter_eof_at = time.monotonic()
                elif source == "helper" and not evidence.get("HELPER_RELEASED"):
                    raise RuntimeError("iOS 辅助 App 在释放会话前退出，见 helper.log")
                continue
            logs[source].write(line)
            logs[source].flush()
            if source == "flutter" and "Build succeeded but the expected app at" in line:
                raise RuntimeError("Flutter 构建产物路径异常，拒绝运行缓存旧包")
            marker = parse_marker(line)
            if marker is None:
                continue
            kind, value = marker
            if (kind in ("READY", "RESULT") and source != "flutter") or (kind.startswith("HELPER_") and source != "helper"):
                raise RuntimeError(f"{kind} 来源不符")
            evidence.setdefault(kind, []).append(value)
            print(line.strip(), flush=True)
            if kind == "READY":
                if len(evidence[kind]) != 1:
                    raise RuntimeError("重复 READY，拒绝重复触发辅助 App")
                if value.get("layer") != "system-integration":
                    raise RuntimeError("READY 不是系统通知接入层，拒绝触发辅助 App")
                if value.get("platform") != args.platform or value.get("phase") != phase:
                    raise RuntimeError("READY 与本轮不符，未启动辅助 App")
                if args.platform == "ios":
                    expected_mode = "simulator-competition" if getattr(args, "simulator", False) else "system-competition"
                    if value.get("mode") != expected_mode:
                        raise RuntimeError("READY 模式与当前设备不符，拒绝启动辅助 App")
                    if getattr(args, "simulator", False):
                        start("helper", ["xcrun", "simctl", "launch", "--terminate-running-process",
                              "--console", args.device, HELPER, "--delay-ms", "0", "--hold-ms", "3000"])
                    else:
                        start("helper", ["xcrun", "devicectl", "device", "process", "launch",
                              "--device", args.device, "--terminate-existing", "--console", HELPER,
                              "--", "--delay-ms", "0", "--hold-ms", "3000"])
                else:
                    # 不清空设备全局日志；-T 1 可能包含一条此前日志，仅作辅助诊断。
                    start("helper-events", [args.adb, "-s", args.device, "logcat", "-T", "1",
                          "-v", "threadtime", "-s", "M9Interrupter:I", "*:S"])
                    launched = command([args.adb, "-s", args.device, "shell", "am", "start", "-W",
                                        "-n", f"{HELPER}/.MainActivity", "--es", "focus", focus,
                                        "--ei", "delayMs", "0", "--ei", "holdMs", "2000"],
                                       directory / "helper.log", timeout=min(30, remaining))
                    if "Error:" in launched or "Exception" in launched:
                        raise RuntimeError("Android 辅助 App 未能启动，见 helper.log")
            elif kind == "HELPER_ERROR":
                raise RuntimeError(f"辅助 App 报错: {value}")
            elif kind == "HELPER_ACQUIRED":
                activate = (["xcrun", "simctl", "launch", args.device, "dev.streamaudio.streamAudioExample"]
                            if getattr(args, "simulator", False) else
                            ["xcrun", "devicectl", "device", "process", "launch", "--device",
                             args.device, "dev.streamaudio.streamAudioExample"])
                command(activate,
                        directory / "activate.log", timeout=min(30, remaining))
        exit_code = processes["flutter"].wait(timeout=3)
    except (OSError, ValueError, RuntimeError, TimeoutError, subprocess.SubprocessError) as error:
        failure = str(error)
    finally:
        for source, process in reversed(list(processes.items())):
            try:
                stop_process(process)
            except (OSError, subprocess.SubprocessError) as error:
                # 清理失败也要排空日志并归档，不能覆盖最初的设备或测试错误。
                cleanup_error = f"{source} 进程清理失败: {error}"
                failure = f"{failure}; {cleanup_error}" if failure else cleanup_error
        for thread in threads:
            thread.join(timeout=2)
        for process in processes.values():
            if process.stdout is not None:
                process.stdout.close()
        # 失败时也保留已收到但尚未消费的最后一批日志。
        while not messages.empty():
            source, line = messages.get_nowait()
            if line:
                logs[source].write(line)
                try:
                    marker = parse_marker(line)
                    if marker:
                        kind, value = marker
                        if (source == "flutter" and kind in ("READY", "RESULT")) or (source == "helper" and kind.startswith("HELPER_")):
                            evidence.setdefault(kind, []).append(value)
                except ValueError as error:
                    failure = failure or str(error)
        for log in logs.values():
            log.close()
        if args.platform == "android" and "READY" in evidence:
            try:
                command([args.adb, "-s", args.device, "shell", "am", "force-stop", HELPER],
                        directory / "cleanup.log", timeout=10)
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                failure = failure or f"辅助 App 清理失败: {error}"
    simulator = getattr(args, "simulator", False)
    errors = validate_evidence(args.platform, phase, focus, evidence, exit_code, failure,
                               simulator=simulator)
    result = {"layer": "system-integration", "phase": phase, "platform": args.platform, "focus": focus,
              "reality": "simulated" if simulator else "physical",
              "passed": not errors, "errors": errors, "flutterExitCode": exit_code,
              "elapsedSeconds": round(time.monotonic() - started, 3),
              "evidence": evidence, "logs": str(directory.relative_to(output))}
    (directory / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    print(f"M9 {'通过' if result['passed'] else '失败'} {name}: {directory}", flush=True)
    return result


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=("ios", "android"), required=True)
    parser.add_argument("--device", required=True, help="设备 UDID 或 adb serial；模拟器须使用精确 UDID")
    parser.add_argument("--simulator", action="store_true", help="显式运行 iOS 模拟器竞争，不计入真机验收")
    parser.add_argument("--team", help="仅本轮 iOS Flutter 构建使用的开发团队 ID")
    parser.add_argument("--helper-app", required=True, type=Path, help="预构建的 .app 或 .apk")
    parser.add_argument("--skip-install", action="store_true")
    parser.add_argument("--phase", choices=PHASES + ("all",), default="playing",
                        help="接入验证默认仅 playing；all 用于可选扩展诊断")
    parser.add_argument("--focus", choices=("transient", "permanent", "all"), default="all")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--flutter", default="flutter")
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--timeout", type=float, default=240, help="单轮总超时秒数，含 Flutter 构建")
    parser.add_argument("--keep-going", action="store_true", help="失败后仍尝试剩余状态")
    args = parser.parse_args(argv)
    if args.simulator and args.platform != "ios":
        parser.error("--simulator 仅适用于 iOS")
    if args.simulator and args.team is not None:
        parser.error("--simulator 不使用开发签名，不能与 --team 同时传入")
    if args.team is not None:
        if args.platform != "ios":
            parser.error("--team 仅适用于 iOS")
        if re.fullmatch(r"[A-Z0-9]{10}", args.team) is None:
            parser.error("--team 必须为 10 位大写字母或数字")
    if args.timeout <= 0:
        parser.error("--timeout 必须大于 0")
    return args


def main(argv=None):
    args = parse_args(argv)
    timestamp = datetime.now(ZoneInfo("Asia/Shanghai")).strftime("%Y-%m-%d_%H%M%S")
    output = (args.output or ROOT / "build" / "validation" / "m9" / timestamp).resolve()
    if output.exists() and any(output.iterdir()):
        print("输出目录非空；请为每次运行指定新目录，避免覆盖旧结果", file=sys.stderr)
        return 2
    output.mkdir(parents=True, exist_ok=True)
    phases = PHASES if args.phase == "all" else (args.phase,)
    focuses = (("transient", "permanent") if args.focus == "all" else (args.focus,)) if args.platform == "android" else (None,)
    summary = {"layer": "system-integration",
               "scope": "extended-diagnostics" if args.phase == "all" else "representative-state",
               "platform": args.platform, "device": args.device, "team": args.team, "startedAt": timestamp,
               "reality": "simulated" if args.simulator else "physical",
               "coverage": ("simulator-system-audio-competition" if args.simulator else
                            "system-audio-competition; not cellular-call acceptance"),
               "requestedCases": len(phases) * len(focuses), "cases": [], "passed": False}
    try:
        summary["deviceInfo"] = check_device(args, output / "setup.log")
        helper = args.helper_app.resolve()
        if not helper.exists():
            raise RuntimeError(f"辅助 App 不存在: {helper}")
        if args.platform == "ios" and not args.simulator:
            # 编译成功不等于已签名；安装前先验证产物，避免部署仍在构建的 App。
            command(["codesign", "--verify", "--deep", "--strict", str(helper)], output / "setup.log")
        if not args.skip_install:
            if args.platform == "ios":
                install = (["xcrun", "simctl", "install", args.device, str(helper)] if args.simulator else
                           ["xcrun", "devicectl", "device", "install", "app", "--device", args.device, str(helper)])
            else:
                install = [args.adb, "-s", args.device, "install", "-r", str(helper)]
            command(install, output / "setup.log", timeout=120)
        for phase in phases:
            for focus in focuses:
                case = run_case(args, phase, focus, output)
                summary["cases"].append(case)
                if not case["passed"] and not args.keep_going:
                    return 1
        summary["passed"] = all(case["passed"] for case in summary["cases"])
        return 0 if summary["passed"] else 1
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        summary["error"] = str(error)
        print(f"M9 失败: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        summary["error"] = "用户中断运行"
        return 130
    finally:
        (output / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
        print(f"M9 汇总: {output / 'summary.json'}", flush=True)


if __name__ == "__main__":
    sys.exit(main())
