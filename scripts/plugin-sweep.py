#!/usr/bin/env python3
"""Tests every effect plug-in, one app launch per plug-in, then random chains.

macOS can't unload plug-in code, so testing hundreds in one process piles them up
(about 150 in one process ran out of thread-local-storage keys and crashed). Here
each plug-in gets a fresh, windowless app (--plugintest-one), which quits after.

A launch that crashes or hangs (killed after --timeout seconds) is recorded as a
failure, and never retried: plug-ins with any result are skipped on the next run.
Copy-protected plug-ins (iLok, eLicenser) come last; one that crashes or hangs most
likely showed a license or "Corrupted Binary" dialog, so it's marked "License problem"
(license-problems.json) and the app never loads it automatically again. Plug-ins whose
license or hardware isn't on this Mac are skipped by the app. When free memory runs
low, it waits before the next launch.

    python3 scripts/plugin-sweep.py [--app PATH] [--timeout 60] [--chains 48] [--retest NAME]

Results: ~/Documents/VE22 Studio/plugin-audio-tests.json
"""
import argparse, json, os, random, subprocess, sys, time

RESULTS = os.path.expanduser("~/Documents/VE22 Studio/plugin-audio-tests.json")
PROBLEMS = os.path.expanduser("~/Documents/VE22 Studio/license-problems.json")


def mark_license_problem(pid, note):
    try:
        with open(PROBLEMS) as f:
            problems = json.load(f)
    except (OSError, ValueError):
        problems = {}
    problems[pid] = note
    with open(PROBLEMS, "w") as f:
        json.dump(problems, f, indent=2, sort_keys=True)


def load():
    try:
        with open(RESULTS) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(data):
    tmp = RESULTS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2, sort_keys=True)
    os.replace(tmp, RESULTS)


def free_memory_percent():
    try:
        out = subprocess.run(["sysctl", "-n", "kern.memorystatus_level"], capture_output=True, text=True).stdout
        return int(out.strip())
    except (OSError, ValueError):
        return 100


def run(app, args, timeout):
    """Runs the app; returns (exit code or None when killed, JSON lines printed)."""
    p = subprocess.Popen([app] + args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        out, _ = p.communicate(timeout=timeout)
        code = p.returncode
    except subprocess.TimeoutExpired:
        p.kill()
        out, _ = p.communicate()
        code = None
    # Some plug-ins print on stdout too (Waves), sometimes on the same line as the result.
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", default=os.path.expanduser("~/Applications/VE22 Studio.app/Contents/MacOS/VE22Studio"))
    ap.add_argument("--timeout", type=float, default=60)
    ap.add_argument("--chains", type=int, default=48)
    ap.add_argument("--retest", action="append", default=[], help="name of a plug-in to test again")
    ap.add_argument("--max", type=int, default=0, help="test at most this many plug-ins")
    a = ap.parse_args()

    data = load()
    for name in a.retest:
        for pid, r in list(data.get("plugins", {}).items()):
            if r.get("name", "").lower() == name.lower():
                del data["plugins"][pid]
                print(f"Will retest {r.get('vendor')} {name}")
    if a.retest:
        save(data)

    code, lines = run(a.app, ["--plugintest-list"], 180)
    listing = next((l for l in lines if "todo" in l), None)
    if listing is None:
        sys.exit(f"Couldn't list the plug-ins (exit {code}).")
    todo = listing["todo"][: a.max] if a.max else listing["todo"]
    lic = listing.get("licenses", {})
    print(f"Licenses: iLok {lic.get('iLok')}; eLicenser {lic.get('eLicenser')}; UAD hardware {lic.get('uadHardware')}")
    skipped = ", ".join(f"{n} {r}" for r, n in sorted(listing.get("skipped", {}).items())) or "none"
    protected = sum(1 for p in todo if p.get("protection"))
    print(f"{listing['effects']} effect plug-ins; skipped: {skipped}; {len(todo)} to test, one launch each ({protected} copy-protected, last).", flush=True)

    for n, p in enumerate(todo, 1):
        while free_memory_percent() < 25:
            print("  (waiting: free memory is low)", flush=True)
            time.sleep(15)
        began = time.time()
        code, lines = run(a.app, ["--plugintest-one", p["id"]], a.timeout)
        result = next((l for l in lines if "plugin" in l), None)
        data = load()
        plugins = data.setdefault("plugins", {})
        if result is None or code is None:
            why = "stopped responding (killed after %d s)" % a.timeout if code is None else "crashed the app (exit %s)" % code
            if p.get("protection"):
                # Its copy protection (license or "Corrupted Binary" dialog) stopped it.
                mark_license_problem(p["id"], f"{p['protection']} plug-in {why} in the sweep")
                why = f"License problem: its {p['protection']} copy protection {why} — not loaded automatically again"
                plugins[p["id"]] = {"name": p["name"], "vendor": p["vendor"], "status": "skipped", "problems": [why]}
            else:
                plugins[p["id"]] = {"name": p["name"], "vendor": p["vendor"], "status": "fail", "problems": [why]}
            data.pop("inProgress", None)
            save(data)
            result = plugins[p["id"]]
        status = result.get("status", "?")
        extra = "" if status == "pass" else "  " + "; ".join(result.get("problems", []))[:160]
        print(f"[{n}/{len(todo)}] {status:5} {p['vendor']} {p['name']} ({time.time() - began:.0f} s){extra}", flush=True)

    if a.chains <= 0:
        return
    data = load()
    # Only versions that fit the input (with a mono mic: no stereo or surround versions).
    fits = set(listing.get("fits", [])) or None
    passed = [pid for pid, r in data.get("plugins", {}).items() if r.get("status") == "pass" and (fits is None or pid in fits)]
    if len(passed) < 2:
        return
    rng = random.Random(2026)
    chains = [rng.sample(passed, 2 + k % 3) for k in range(a.chains - 8)]
    chains += [rng.sample(passed, min(8, len(passed))) for _ in range(5)]
    chains += [[p, p] for p in rng.sample(passed, 3)]
    done = data.get("chains", {})
    chains = [c for c in chains if " → ".join(c) not in done]
    names = {pid: r.get("name", pid) for pid, r in data.get("plugins", {}).items()}
    print(f"Chains: {len(chains)} to test, one launch each.", flush=True)
    for n, c in enumerate(chains, 1):
        code, lines = run(a.app, ["--plugintest-chain", ",".join(c)], a.timeout * 2)
        result = next((l for l in lines if "chain" in l), None)
        if result is None:
            why = "stopped responding" if code is None else "crashed the app (exit %s)" % code
            data = load()
            data.setdefault("chains", {})[" → ".join(c)] = {"status": "fail", "problems": [why]}
            data.pop("chainInProgress", None)
            save(data)
            result = {"status": "fail", "problems": [why]}
        print(f"[chain {n}/{len(chains)}] {result.get('status', '?'):5} " + " → ".join(names.get(p, p) for p in c), flush=True)


if __name__ == "__main__":
    main()
