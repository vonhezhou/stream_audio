"""Sample native iOS Simulator or macOS decoder/output processes from the Mac host."""
import argparse
import json
from pathlib import Path
import subprocess
import time
import sys

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("out", type=Path)
parser.add_argument("--requests", type=int, default=9600)
parser.add_argument("--platform", choices=("ios", "macos"), default="ios")
args = parser.parse_args()
if args.requests < 3 or args.requests % 3:
    parser.error("Expected complete MP3/ADTS/Ogg cycles")
subprocess.run([sys.executable, "tool/m6/build_sequence_soak.py", "--platform", "fixtures"],
               cwd=root, check=True)
args.out.mkdir(parents=True, exist_ok=False)
footprint = root / f"build/validation/m6/{args.platform}_footprint"
subprocess.run(["xcrun", "clang", "-Wall", "-Werror", "tool/m6/macos_footprint.c",
                "-o", footprint], cwd=root, check=True)
script = "check_ios.sh" if args.platform == "ios" else "check_decoded_macos.sh"
with (args.out / "resources.jsonl").open("w") as samples, (args.out / "playback.log").open("w") as log:
    with subprocess.Popen(["sh", f"tool/pcm_sequence/{script}", "--soak", str(args.requests)],
                          cwd=root, stdout=subprocess.PIPE, text=True) as child:
        first = child.stdout.readline()
        log.write(first)
        log.flush()
        if not first.startswith("pid "):
            raise RuntimeError("Missing native process ID")
        pid = str(int(first.split()[1]))
        start = time.monotonic()
        while child.poll() is None:
            usage = subprocess.run([footprint, pid], capture_output=True, text=True)
            rss = subprocess.run(["ps", "-o", "rss=", "-p", pid], capture_output=True, text=True)
            if usage.returncode == 0 and rss.returncode == 0:
                print(json.dumps(dict(elapsedSec=round(time.monotonic()-start, 3),
                                      rssBytes=int(rss.stdout)*1024, footprintBytes=int(usage.stdout))),
                      file=samples, flush=True)
            try:
                child.wait(timeout=15)
            except subprocess.TimeoutExpired:
                pass
        result = child.stdout.read()
        log.write(result)
        print(result, end="")
        if child.returncode or result.strip() != f"completed {args.requests} {args.requests*384000} gaps 0":
            raise SystemExit(child.returncode or 1)
        if not samples.tell():
            raise RuntimeError("Missing resource samples")
