#!/usr/bin/env python3
"""Checks how every installed plug-in can be resized, and switches resizing on where it works.

One app launch per plug-in (--sizecheck-one): a separate copy of the plug-in opens in a window at
the top left for a few seconds, the app works out how it can be made bigger and saves it to the
plug-in's profile (~/Documents/VE22 Studio/plugin-profiles.json):

  own size steps          the plug-in offers sizes of its own; the size menu and corner use them
  redraws at any size     it's given the new size and redraws sharply (FabFilter)
  magnified by the window it can't redraw bigger; the window scales its drawing (older plug-ins)
  magnified on the GPU    it keeps its own size (Waves): Core Animation draws it bigger and clicks
                          are passed on where they look. Checked from pictures of the window;
                          "unconfirmed" means the pictures didn't prove it, so try it by hand.

Close VE22 Studio first: the open app keeps its own copy of the profiles and would write over
what this learns. Don't touch the windows that flash up top left while it runs.

    python3 scripts/size-check.py                 plug-ins not checked yet or stuck at their own size
    python3 scripts/size-check.py --all           every plug-in again
    python3 scripts/size-check.py --only "CLA-76" plug-ins whose name contains this (repeatable)
    python3 scripts/size-check.py --skip-waves    leave Waves out
    python3 scripts/size-check.py --list          just show what's known, check nothing
    python3 scripts/size-check.py --missing-art   only plug-ins the browser has no picture for (takes their picture)

Results: ~/Documents/VE22 Studio/plugin-size-check.json
"""
import argparse, json, os, subprocess, sys, time

RESULTS = os.path.expanduser("~/Documents/VE22 Studio/plugin-size-check.json")


def run(app, args, timeout):
    p = subprocess.Popen([app] + args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        out, _ = p.communicate(timeout=timeout)
        code = p.returncode
    except subprocess.TimeoutExpired:
        p.kill()
        out, _ = p.communicate()
        code = None
    lines = []
    for line in out.splitlines():
        start = line.find("{")
        if start < 0:
            continue
        try:
            lines.append(json.loads(line[start:]))
        except ValueError:
            pass
    return code, lines


def free_memory_percent():
    try:
        out = subprocess.run(["sysctl", "-n", "kern.memorystatus_level"], capture_output=True, text=True).stdout
        return int(out.strip())
    except (OSError, ValueError):
        return 100


def app_running():
    out = subprocess.run(["pgrep", "-x", "VE22Studio"], capture_output=True, text=True).stdout
    return bool(out.strip())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", default=os.path.expanduser("~/Applications/VE22 Studio.app/Contents/MacOS/VE22Studio"))
    ap.add_argument("--timeout", type=float, default=45)
    ap.add_argument("--all", action="store_true", help="check every plug-in again")
    ap.add_argument("--only", action="append", default=[], help="plug-ins whose name contains this")
    ap.add_argument("--skip-waves", action="store_true")
    ap.add_argument("--list", action="store_true", help="show what's known and stop")
    ap.add_argument("--missing-art", action="store_true", help="only plug-ins with no picture yet (one per plug-in, any format)")
    a = ap.parse_args()

    if not os.path.exists(a.app):
        sys.exit(f"VE22 Studio isn't at {a.app} (build it with Build and Launch.command, or pass --app).")
    if app_running():
        sys.exit("VE22 Studio is open: quit it first (it would write over what the check learns).")

    code, lines = run(a.app, ["--sizecheck-list"], 120)
    listing = next((l["sizecheckList"] for l in lines if "sizecheckList" in l), None)
    if listing is None:
        sys.exit(f"Couldn't list the plug-ins (exit {code}). Is this build 0.21.39 or newer?")

    def label(p):
        return f"{p['vendor']} {p['name']}"

    if a.list:
        for p in listing:
            extra = f"  ({p['skip']})" if p["skip"] else ""
            own = f"  own size {p['own']}" if p["own"] else ""
            print(f"{p['state']:20} {label(p)}{own}{extra}")
        return

    todo = []
    for p in listing:
        if p["skip"]:
            continue
        if a.skip_waves and "waves" in p["vendor"].lower():
            continue
        if a.only and not any(o.lower() in p["name"].lower() for o in a.only):
            continue
        if a.missing_art:
            if p.get("art"):
                continue
        elif not a.all and not a.only and p["state"] != "not checked":
            continue
        todo.append(p)
    if a.missing_art:
        # One launch per plug-in, not per format: its picture serves its other formats and mono/stereo versions.
        seen, unique = set(), []
        for p in todo:
            key = (p["vendor"].lower().replace(" ", "").replace("-", ""), p["name"].lower().replace(" (m)", "").replace(" (s)", "").replace(" (m->s)", ""))
            if key not in seen:
                seen.add(key); unique.append(p)
        todo = unique
    skipped = [p for p in listing if p["skip"]]
    print(f"{len(listing)} effect plug-ins; {len(skipped)} left out (license or hardware not here); "
          f"{len(todo)} to check, one launch each.", flush=True)

    try:
        with open(RESULTS) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        saved = {}

    counts = {}
    for n, p in enumerate(todo, 1):
        while free_memory_percent() < 25:
            print("  (waiting: free memory is low)", flush=True)
            time.sleep(15)
        began = time.time()
        code, lines = run(a.app, ["--sizecheck-one", p["id"]], a.timeout)
        r = next((l for l in lines if "sizecheck" in l), None)
        if r is None:
            r = {"result": "error", "why": "stopped responding" if code is None else f"the app quit (exit {code})"}
        r.update({"name": p["name"], "vendor": p["vendor"], "checked": time.strftime("%Y-%m-%d %H:%M")})
        saved[p["id"]] = r
        with open(RESULTS + ".tmp", "w") as f:
            json.dump(saved, f, indent=2, sort_keys=True)
        os.replace(RESULTS + ".tmp", RESULTS)
        result = r.get("result", "?")
        counts[result] = counts.get(result, 0) + 1
        own = f" [{r['own']}]" if r.get("own") else ""
        change = f" ({r['before']} -> {r['after']})" if r.get("before") and r.get("after") and r["before"] != r["after"] else ""
        print(f"[{n}/{len(todo)}] {result:11} {label(p)}{own}: {r.get('why', '')}{change} ({time.time() - began:.0f} s)", flush=True)
        time.sleep(0.5)

    print("\nSummary: " + (", ".join(f"{v} {k}" for k, v in sorted(counts.items())) or "nothing to check"))
    stuck = [v for v in saved.values() if v.get("result") == "unconfirmed"]
    if stuck:
        print("Set to GPU magnify but not confirmed (drag their window corner to check): " + ", ".join(f"{v['vendor']} {v['name']}" for v in stuck))


if __name__ == "__main__":
    main()
