#!/usr/bin/env python3
"""Runs one VE22 Studio test launch at a time, gently, and stops it if the Mac gets strained.

    python3 scripts/safe-test.py [--app PATH] [--max-mb 2500] [--quiet-s 60] -- --chaintest --parts 1,2

- One at a time: a lock file (~/Documents/VE22 Studio/safe-test.lock) refuses a second run.
- Lower priority: the app runs under `nice -n 10`, so the Mac (and your audio) stay responsive.
- Memory cap: stops the test if the app passes --max-mb of real memory, or if the Mac's free
  memory falls under 15 % or memory pressure reaches "warn".
- Watchdog: stops the test if it prints nothing for --quiet-s seconds (default 60).
- Plug-ins that crashed or took the app down before stay skipped: the app reads
  license-problems.json (PluginLicenses.skipReason); this script lists them first.

Stopping uses SIGTERM, then SIGKILL after 5 s (no "quit unexpectedly" window for either).
Output goes to stdout as it arrives. Exit code: the app's, or 3 when the script stopped it.
"""
import argparse, json, os, subprocess, sys, time, signal, re

DOCS = os.path.expanduser("~/Documents/VE22 Studio")
LOCK = os.path.join(DOCS, "safe-test.lock")


def free_percent():
    try:
        out = subprocess.run(["memory_pressure", "-Q"], capture_output=True, text=True, timeout=10).stdout
        m = re.search(r"free percentage:\s*(\d+)", out)
        return int(m.group(1)) if m else 100
    except Exception:
        return 100


def pressure_level():
    try:
        out = subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"], capture_output=True, text=True, timeout=5).stdout
        return int(out.strip() or 1)  # 1 normal, 2 warn, 4 critical
    except Exception:
        return 1


def rss_mb(pid):
    try:
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout
        return int(out.strip() or 0) / 1024
    except Exception:
        return 0


def skipped_plugins():
    path = os.path.join(DOCS, "license-problems.json")
    try:
        return json.load(open(path))
    except Exception:
        return {}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", default=os.path.expanduser("~/Applications/VE22 Studio.app/Contents/MacOS/VE22Studio"))
    ap.add_argument("--max-mb", type=float, default=2500)
    ap.add_argument("--quiet-s", type=float, default=60)
    ap.add_argument("args", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    args = a.args[1:] if a.args[:1] == ["--"] else a.args

    if os.path.exists(LOCK):
        try:
            pid = int(open(LOCK).read().strip())
            os.kill(pid, 0)
            print(f"[safe-test] another test is running (pid {pid}); not starting a second one", flush=True)
            return 2
        except (ValueError, ProcessLookupError, PermissionError):
            pass
    open(LOCK, "w").write(str(os.getpid()))
    try:
        skips = skipped_plugins()
        if skips:
            print(f"[safe-test] skipped plug-ins (crashed or took the app down before): {len(skips)}", flush=True)
            for k, v in skips.items():
                print(f"[safe-test]   {k}: {v}", flush=True)
        if free_percent() < 20 or pressure_level() >= 2:
            print("[safe-test] the Mac is already low on memory; not starting", flush=True)
            return 3
        p = subprocess.Popen(["nice", "-n", "10", a.app] + args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             bufsize=0)
        os.set_blocking(p.stdout.fileno(), False)
        last_out = time.time()
        peak = 0.0
        reason = None
        buf = b""
        while p.poll() is None:
            time.sleep(0.5)
            try:
                chunk = p.stdout.read()
            except Exception:
                chunk = None
            if chunk:
                last_out = time.time()
                sys.stdout.write(chunk.decode("utf-8", "replace"))
                sys.stdout.flush()
            mb = rss_mb(p.pid)
            peak = max(peak, mb)
            if mb > a.max_mb:
                reason = f"the app used {mb:.0f} MB (cap {a.max_mb:.0f})"
            elif int(time.time()) % 5 == 0 and (free_percent() < 15 or pressure_level() >= 2):
                reason = "the Mac got low on memory"
            elif time.time() - last_out > a.quiet_s:
                reason = f"no progress for {a.quiet_s:.0f} s"
            if reason:
                p.terminate()
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    p.kill()
                break
        rest = p.stdout.read() if p.stdout else None
        if rest:
            sys.stdout.write(rest.decode("utf-8", "replace"))
        print(json.dumps({"safeTest": "stopped" if reason else "finished", "reason": reason,
                          "exit": p.returncode, "peakMB": round(peak)}), flush=True)
        return 3 if reason else (p.returncode or 0)
    finally:
        try:
            os.remove(LOCK)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
