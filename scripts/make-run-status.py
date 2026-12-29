#!/usr/bin/env python3
"""Writes app/Madeira/run-status.json (the "Does it run?" status labels) from our own records.

usage: make-run-status.py --newest "0.3.4 (304)" --core-changed "0.3.4 (304)" [--results scripts/run-results.txt]
                          [--out app/Madeira/run-status.json] [--extra extra.json] [--check]

  --newest        the build this file ships in
  --core-changed  the newest build that changed Wine, FEX or DXMT (every game uses them):
                  a result tested before it gets the Retest flag
  --extra         optional JSON {"<first key>": {"sentry": "...", "reports": "..."}} with Sentry
                  crash counts and Get Help report counts in words, when someone has pulled them
  --check         only validate; exit 1 on any problem

Only proven results go in: every line of run-results.txt must name its source. A game with no
line is left out, and the app shows it as "Not tested yet". Nothing here guesses a tier.

One failed or short run never replaces a good result (compat-keep-good, Dec 26 2026: Black Ops II said
"Doesn't run" from one run). It is left out until a line says that more runs bear it out:
  confirmed | <first key> | <device> | <build> | <how many failed starts> | <source>
  logs-through | <time of the newest player log the list was held against>
Both are written by the project's tools/run-results/refresh.py update, which also adds the rows that newer logs
contradict. Run it before this script, for every build.
"""
import argparse, json, re, sys, datetime
from pathlib import Path

TIERS = {"runsWell", "runsWithFixes", "runsWithProblems", "startsOnly", "doesntRun"}
DEVICES = {"iPhone", "iPad", "unknown"}
BAD = {"doesntRun", "startsOnly"}
FROM_LOG = re.compile(r"^(daily/|library/)")  # sources that are one player run's log
KEY = re.compile(r"^(steam:\d+|exe:[^,\s][^,]*\.exe|title:[^,]+)$")


# A nightly is named "0.3.M (N)"; N is the build number. From 0.3.4 on the number follows the name
# (build-number-304, the maintainer Dec 23 2026 11:28 PM MT: 0.3.4 is build 304, 0.3.5 is 305: 0.3.M is 300 + M).
# The four older names are the only others whose N is known without the "(N)".
NAMED = {"0.3.0": 233, "0.3.1": 234, "0.3.2": 235, "0.3.3": 236}


def named(name):
    """The build number a name stands for by itself, or None: the four above, and 300 + M for 0.3.M from 0.3.4 on."""
    m = re.fullmatch(r"0\.3\.(\d+)", name)
    return NAMED.get(name, 300 + int(m[1]) if m and int(m[1]) >= 4 else None)


def build_number(build):
    """The build number that ranks a result: 0.2.N, "0.3.M (N)" and a bare N give N, and a name in
    NAMED its number; anything else (Wave 5, build 67, public 0.2.0) is older than every nightly."""
    build = build.strip()
    m = re.fullmatch(r"0\.2\.(\d+)|0\.\d+\.\d+ \((\d+)\)|(\d+)", build)
    return int(next(g for g in m.groups() if g)) if m else (named(build) or -1)


def build_problem(build):
    """Why this build can't be ranked, or None: a new-style name with no number, or the wrong one."""
    m = re.fullmatch(r"(0\.(?:[3-9]|\d\d+)\.\d+)(?: \((\d+)\))?", build.strip())
    if m and not m[2] and named(m[1]) is None:
        return f"build {build!r} needs its build number: \"{m[1]} (N)\""
    if m and m[2] and (named(m[1]) or int(m[2])) != int(m[2]):
        return f"build {build!r}: {m[1]} is build {named(m[1])}"
    return None


def keep_good(game, confirmed):
    """Leaves out the failed log results that stand after a good one with no "confirmed" line; returns them."""
    held = []
    for device in ("iPhone", "iPad"):
        while True:
            mine = [r for r in game["results"] if r["device"] == device]
            if not (mine and mine[-1]["tier"] in BAD and FROM_LOG.match(mine[-1]["source"])
                    and (device, mine[-1]["build"]) not in confirmed
                    and any(r["tier"] not in BAD for r in game["results"] if r["device"] in (device, "unknown"))):
                break
            held.append(mine[-1])
            game["results"] = [r for r in game["results"] if r is not mine[-1]]
    return held


def parse(path):
    """games, problems, the failed results left out as (title, result), the time of the newest log used"""
    games, problems, hand, confirmed, through = {}, [], [], [], None
    for n, raw in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = [x.strip() for x in line.split(" | ")]
        if f[0] == "hand":
            # hand | <first key> | <config line> | <source>: a line the player adds by hand.
            if len(f) != 4 or not f[2] or not f[3] or f[3] == "-":
                problems.append(f"line {n}: hand lines are: hand | <first key> | <config line> | <source>"); continue
            hand.append((n, f[1].lower(), f[2]))
            continue
        if f[0] == "confirmed":
            if len(f) != 6 or f[2] not in DEVICES or not f[4] or not f[5] or f[5] == "-":
                problems.append(f"line {n}: confirmed lines are: confirmed | <first key> | <device> | <build> | <failed starts> | <source>"); continue
            confirmed.append((n, f[1].lower(), (f[2], f[3])))
            continue
        if f[0] == "logs-through":
            if len(f) != 2 or not re.match(r"\d{4}-\d\d-\d\dT\d\d:\d\dZ$", f[1]):
                problems.append(f"line {n}: logs-through lines are: logs-through | 2026-12-26T14:35Z"); continue
            through = f[1]
            continue
        if len(f) != 9:
            problems.append(f"line {n}: {len(f)} fields, want 9"); continue
        keys, title, device, tier, build, summary, source, last, first = f
        keys = [k.strip().lower() for k in keys.split(",") if k.strip()]
        bad = [k for k in keys if not KEY.match(k)]
        if not keys or bad: problems.append(f"line {n}: bad keys {bad or keys}")
        if device not in DEVICES: problems.append(f"line {n}: device {device!r}")
        if tier not in TIERS: problems.append(f"line {n}: tier {tier!r}")
        if not source or source == "-": problems.append(f"line {n}: no source (only proven results)")
        if not build or not summary: problems.append(f"line {n}: build and summary are needed")
        if build_problem(build): problems.append(f"line {n}: {build_problem(build)}")
        game = games.setdefault(keys[0], {"keys": [], "title": title, "results": []})
        for k in keys:
            if k not in game["keys"]: game["keys"].append(k)
        game["results"].append({"device": device, "tier": tier, "build": build, "summary": summary, "source": source})
        if last != "-": game["lastGood"] = last
        if first != "-": game["firstGood"] = first
    seen = {}
    for first_key, game in games.items():
        for k in game["keys"]:
            if k in seen and seen[k] != first_key:
                problems.append(f"key {k} names two games ({seen[k]}, {first_key})")
            seen[k] = first_key
    for n, key, text in hand:
        game = games.get(seen.get(key, ""))
        if game is None:
            problems.append(f"line {n}: hand line for {key}, which has no result"); continue
        lines = game.setdefault("handLines", [])
        if text in lines:
            problems.append(f"line {n}: hand line {text!r} is already there for {key}"); continue
        lines.append(text)
    proven = {}
    for n, key, what in confirmed:
        game = games.get(seen.get(key, ""))
        if game is None or not any((r["device"], r["build"]) == what and r["tier"] in BAD for r in game["results"]):
            problems.append(f"line {n}: confirmed line for {key} on {' '.join(what)}, which has no failed result"); continue
        proven.setdefault(seen[key], set()).add(what)
    held = [(g["title"], r) for k, g in games.items() for r in keep_good(g, proven.get(k, set()))]
    return games, problems, held, through


def public_source(text):
    """(public-text-names, 0.3.5) run-status.json ships in the app: no maintainer's name or internal notes."""
    text = re.sub(r"\bhis (call|report|ask)( [A-Z][a-z]{2} \d{1,2})? \(project memory\)", "maintainer's note", text)
    text = re.sub(r" ?\(project memory\)", "", text)
    text = re.sub(r"\bthe maintainer's\b", "the maintainer's", text)
    return re.sub(r"\bthe maintainer\b", "maintainer", text)


def main():
    ap = argparse.ArgumentParser()
    root = Path(__file__).resolve().parent.parent
    ap.add_argument("--results", default=str(root / "scripts/run-results.txt"))
    ap.add_argument("--out", default=str(root / "app/Madeira/run-status.json"))
    ap.add_argument("--newest", required=True)
    ap.add_argument("--core-changed", required=True)
    ap.add_argument("--extra")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    for value in (a.newest, a.core_changed):
        if build_problem(value) or build_number(value) < 0:
            sys.exit(build_problem(value) or f"{value!r}: --newest and --core-changed must look like \"0.3.4 (304)\", 0.2.236 or 304")

    games, problems, held, through = parse(a.results)
    extra = json.loads(Path(a.extra).read_text()) if a.extra else {}
    core = build_number(a.core_changed)
    for first_key, game in games.items():
        # Builds that have no build number (Wave 13, Test 16, build 67) all rank the same; on a tie the
        # later line in run-results.txt wins, so add newer results below older ones.
        newest = max(enumerate(game["results"]), key=lambda ir: (build_number(ir[1]["build"]), ir[0]))[1]
        tested = build_number(newest["build"])
        game["retest"] = tested < core
        if game["retest"]:
            # The app says the words, with its own build as "latest" (RunStatusStore.runningBuild).
            game["retestBuild"] = newest["build"]
        for field in ("sentry", "reports"):
            if extra.get(first_key, {}).get(field):
                game[field] = extra[first_key][field]

    if problems:
        print("\n".join(problems), file=sys.stderr)
        sys.exit(1)
    print(f"{len(games)} games, {sum(len(g['results']) for g in games.values())} results, "
          f"{sum(g['retest'] for g in games.values())} with Retest")
    for title, r in held:
        print(f"  not shown, one failed run after a good one: {title} ({r['device']}) {r['tier']} on {r['build']}")
    if a.check:
        return
    for game in games.values():
        for r in game["results"]:
            r["source"] = public_source(r.get("source", ""))
    out = {"version": 1, "generated": datetime.date.today().isoformat(), "newestBuild": a.newest,
           **({"logsThrough": through} if through else {}),
           "games": sorted(games.values(), key=lambda g: g["title"].lower())}
    Path(a.out).write_text(json.dumps(out, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    print("wrote", a.out)


if __name__ == "__main__":
    main()
