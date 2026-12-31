#!/usr/bin/env python3
"""An extension's worker and content worlds across revives, reloads and stalls.

Drives a running test world (YAB_PROBE=WORLD, bench on) that has the
extension installed: each round restarts it one way, then asks whether its
own code ran in the worker (its listener report) and counts its content worlds
in a page.

    python3 evals/extension-empty-worker/run.py --world bw-empty --id ID --rounds 6

`--scenario early-close` loads a fixture instead and closes its host page before the worker
reports (WebKit's idle unload), then takes each revive path in turn. After each it prints a
verdict: whether the new worker reported, and whether WebKit created it in its client's
process, from WebKit's and Pane's own log lines:

    python3 evals/extension-empty-worker/run.py --world t114 --scenario early-close
    python3 evals/extension-empty-worker/run.py --world t119 --scenario early-close \
        --close-at 5 --first-at 6 --paths revive --repeat 3

`--scenario replaced-worker` is the incident of WebKit bug 324754: the worker's process, page-less
while a page of the extension elsewhere is its client, dies, and WebKit starts a replacement that
never showed a page. Run it through world.sh, which gives each repeat a world of its own
(the restart budget is per world). `--baseline` takes the toolbar popup's restarts instead of waiting for Pane's
own recovery, and counts a repeat when the failure reproduces; run with `YAB_TEST_NO_REPLACED_WORKER=1`
for the base's behavior in this build. `--hold MODE` keeps the replacement up with pages of the extension in tabs
(`close`, `navigate`, `switch`, `sleep`, `two` ends the hold by closing the tab, navigating it to a website and closing it,
navigating it and selecting another tab, sleeping it, or closing two in turn; `frame` embeds the page in a website's tab
instead) and checks that Pane spends no restart until the
hold ends, then recovers by itself:

    evals/extension-empty-worker/world.sh "build/Pane Dev.app" -- --scenario replaced-worker --repeat 3
    YAB_TEST_NO_REPLACED_WORKER=1 evals/extension-empty-worker/world.sh "build/Pane Dev.app" -- \
        --scenario replaced-worker --baseline --repeat 3
    evals/extension-empty-worker/world.sh "build/Pane Dev.app" -- --scenario replaced-worker --hold close --repeat 3

`--scenario foreign-end` checks that Pane's way of ending a process leaves a website's service-worker process alone.

Every scenario ends with a `{"event": "summary", "pass": bool, "pane_lines": N, ...}` line and exits 0 only when `pass` is
true; `pane_lines` counts the log lines read from the app under test, so a run that read none can be told. compare-base.sh
runs early-close, idle-unload or failing-wakes on origin/canary's build and this one.

`--fixture never-idle` (in a world of its own) is a worker whose start outlasts Pane's wait for its
process to leave.

`--scenario idle-unload` closes nothing: it waits for WebKit's own idle unload of the host page,
then takes the wake path and prints the same verdict:

    python3 evals/extension-empty-worker/run.py --world t119 --scenario idle-unload --repeat 2
"""
import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yab_socket  # noqa: E402


FIXTURES = Path(__file__).resolve().parent / "fixtures"
NAMES = {"slow-report": "Slow Report", "never-idle": "Never Idle", "replaced-worker": "Replaced Worker"}
FRESH = "creating a new service worker process"
SAID = ("Extensions:", "Created service worker", "registerWorkerClientProcess", "unregisterWorkerClientProcess",
        "WebProcessPool::establishRemoteWorkerContextConnectionToNetworkProcess", "requestTermination", "shutDown")


def stamp(at=None):
    """The unified log's own local-time form, which sorts as text."""
    at = time.time() if at is None else at
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(at)) + f".{int(at % 1 * 1000):03d}"


APP = Path(__file__).resolve().parents[2] / "build" / "Pane Dev.app"
LINES_READ = 0


def pane_log(since):
    """The app under test's and WebKit's lines about its worker, from the wall-clock time `since` on, each led by its full timestamp.

    With T409_APP_PID set (world.sh does) only that process's lines, so a run never reads the one before it.
    """
    global LINES_READ
    app = APP
    pid = os.environ.get("T409_APP_PID", "")
    only = f" AND processID == {int(pid)}" if pid.isdigit() else ""
    said = " OR ".join(f'eventMessage CONTAINS "{m}"' for m in SAID)
    out = subprocess.run(
        ["/usr/bin/log", "show", "--start", stamp(since)[:19], "--predicate",
         f'process == "pane" AND processImagePath CONTAINS "{app}"{only} AND ({said})',
         "--style", "compact"], capture_output=True, text=True, check=False).stdout
    lines = [line for line in out.splitlines()[1:] if line[:23] >= stamp(since)]
    LINES_READ += len(lines)
    return lines


def placed(lines, since):
    """The last worker WebKit created from `since` on, and the client that registered for one."""
    after = [line for line in lines if line[:23] >= stamp(since)]
    last = lambda pattern: next((int(m.group(1)) for m in (re.search(pattern, l) for l in reversed(after)) if m), None)
    return last(r"Created service worker \d+ in process PID (\d+)"), last(r"registerWorkerClientProcess.*clientPID=(\d+)")


def summary(ok, **fields):
    """The last line of every scenario; the exit status follows `pass`."""
    fields.setdefault("pane_lines", LINES_READ)
    print(json.dumps({"event": "summary", **fields, "pass": bool(ok)}), flush=True)
    return bool(ok)


def failing_wakes(life, a):
    """Five failing wakes in a row: at most three restarts, and one "stopped restarting" line."""
    t = time.time()
    time.sleep(a.settle)
    for n in range(5):
        print(json.dumps({"event": "force-wake", "n": n + 1, **life("force-wake")}), flush=True)
        time.sleep(a.settle)
    lines = [l for l in pane_log(t) if "Extensions:" in l and "restart (" in l]
    restarts = len([l for l in lines if "refused" not in l])
    return summary(restarts <= 3, scenario="failing-wakes", restart_lines=restarts, failed_paths=[] if restarts <= 3 else ["budget"],
                   stopped_lines=len([l for l in lines if "stopped restarting" in l]), lines=lines)


def fresh_start(ask, life, eid):
    """Unloads it, lets its processes leave, loads it again, and returns when its worker started."""
    life("unload")
    # Up to a minute: a first install can still be in never-idle's 28 s start.
    for _ in range(240):
        if not any(row.get("workers") for row in life("hosts")["census"]):
            break
        time.sleep(0.25)
    else:
        print(json.dumps({"event": "warning", "text": "a worker process stayed after unload"}), flush=True)

    # Both block until the worker finishes its 15 s start; the wake starts one WebKit left asleep.
    def load():
        life("load")
        life("wake")

    threading.Thread(target=load, daemon=True).start()
    for _ in range(600):
        now = life("hosts")
        if any(row["pid"] == now["current"] and row.get("workers") for row in now["census"] if now["current"]):
            return time.monotonic()
        time.sleep(0.1)
    sys.exit("its worker didn't start")


def take(life, path, a, closed):
    """One revive path, and the verdict on the worker that came after it."""
    began, t = time.time(), time.monotonic()
    did = life(path)
    heard = {"reported": False}
    while time.monotonic() - t < a.patience:
        heard = life("heard")
        # A report from before this path is the worker it replaces.
        if heard.get("reported") and heard["ago"] < time.monotonic() - t:
            break
        heard = {"reported": False}
        time.sleep(0.5)
    took = round(time.monotonic() - t, 1)
    time.sleep(a.settle)
    lines = pane_log(closed)
    created, client = placed(lines, began)
    verdict = {"event": "verdict", "path": path, "reported": bool(heard.get("reported")),
               "onConnect": "runtime.onConnect" in heard.get("events", []), "after": took,
               "created_in": created, "client": client, "beside_client": created is not None and created == client,
               "fresh_worker_processes": sum(FRESH in l for l in lines),
               "pane": [l for l in lines if "Extensions:" in l]}
    print(json.dumps({"event": path, "did": did, "hosts": life("hosts"), "log": lines}), flush=True)
    print(json.dumps(verdict), flush=True)
    return verdict


def idle_unload(life, a):
    """Waits for WebKit to unload the idle host page itself, then wakes it."""
    since, t = time.time(), time.monotonic()
    while life("hosts")["current"]:
        if time.monotonic() - t > 240:
            sys.exit("WebKit didn't unload its idle page")
        time.sleep(2)
    print(json.dumps({"event": "idle unload", "after": round(time.monotonic() - t, 1), **life("hosts")}), flush=True)
    return take(life, "wake", a, since)


def install_fixture(ask, a, fixture=None):
    """The fixture extension's id, installing it into the world first when it isn't there."""
    fixture = fixture or a.fixture
    name = NAMES[fixture]
    listed = lambda: ask({"do": "extensions"}).get("extensions", [])
    ext = next((x for x in listed() if x.get("name") == name), None)
    if not ext:
        ask({"do": "ext-folder", "path": str(FIXTURES / fixture), "yes": True}, timeout=60)
    for _ in range(120):
        ext = ext or next((x for x in listed() if x.get("name") == name), None)
        if ext and ask({"do": "ext-diagnostics", "id": ext["id"]}).get("loaded"):
            break
        time.sleep(0.5)
    if not ext:
        sys.exit("the fixture didn't install")
    return ext["id"]


def reported_since(life, t):
    """Whether the worker has reported its listeners since the wall-clock time `t`."""
    heard = life("heard")
    return bool(heard.get("reported")) and heard["ago"] < time.time() - t


def restart_lines(lines):
    """The restarts Pane made: not the ones it refused or held back."""
    return [l for l in lines if "restart (" in l and "refused" not in l and "held" not in l]


def after(lines, at):
    return [l for l in lines if l[:23] >= stamp(at)]


def replaced_worker(ask, a):
    """One world: the host page moves to a new process, the worker's old process dies, WebKit starts a replacement."""
    eid = install_fixture(ask, a, "replaced-worker")
    life = lambda step, **kw: ask({"do": "ext-lifecycle", "id": eid, "step": step, **kw}, timeout=90)
    fresh_start(ask, life, eid)
    for _ in range(120):
        if life("heard").get("reported"):
            break
        time.sleep(0.5)
    else:
        return summary(False, scenario="replaced-worker", error="the worker never reported")
    # WebKit unloads the idle host page by itself; the busy worker keeps its process, now with no page.
    began = time.monotonic()
    while life("hosts")["current"]:
        if time.monotonic() - began > 120:
            return summary(False, scenario="replaced-worker", error="WebKit didn't unload the host page")
        time.sleep(1)
    split = life("split-host")
    server = yab_socket.serve_folder(FIXTURES / "website") if a.hold else None
    try:
        return replaced_worker_in(ask, a, eid, life, split, server)
    finally:
        if server:
            server.shutdown()


def replaced_worker_in(ask, a, eid, life, split, server):
    holders, site = [], None
    if a.hold == "frame":
        page = ask({"do": "ext-diagnostics", "id": eid}).get("background_url", "").rsplit("/", 1)[0] + "/page.html"
        site = ask({"do": "open", "url": yab_socket.url(server, "/frame.html?src=" + quote(page, safe=""))})
    elif a.hold:
        holders = [ask({"do": "ext-page", "id": eid, "path": "page.html"}) for _ in range(2 if a.hold == "two" else 1)]
        # In front, so a holder tab can be put to sleep.
        site = ask({"do": "open", "url": yab_socket.url(server, "/index.html")})
        if a.hold in ("navigate", "switch"):
            # In a real window's stage, as a person's tab is: a tab the bench never selected is kept by its offscreen room.
            ask({"do": "select", "id": holders[0].get("id")})
    time.sleep(1)
    census = life("hosts")["census"]
    olds = [pid for pid in split.get("old", []) if any(r["pid"] == pid and r["pages"] == 0 for r in census)]
    if a.hold and len(olds) != 1:
        return summary(False, scenario="replaced-worker", error="a tab landed in the worker's process", split=split, census=census)
    if len(olds) != 1 or not split.get("new"):
        return summary(False, scenario="replaced-worker", error="the page did not move out of a page-less worker process", split=split, census=census)
    old = olds[0]
    listed = {r["pid"] for r in census}
    flag = next(r.get("workers") for r in census if r["pid"] == old)
    print(json.dumps({"event": "split", **split, "old_runs_workers": flag, "census": census}), flush=True)
    killed = time.time()
    os.kill(old, signal.SIGKILL)
    replacement, flags = None, []
    for _ in range(25):
        fresh = [r for r in life("hosts")["census"] if r["pid"] not in listed and r["pages"] == 0]
        if fresh:
            replacement = fresh[0]["pid"]
            flags.append(fresh[0].get("workers"))
            break
        time.sleep(0.1)
    listed_at = time.time()
    print(json.dumps({"event": "killed", "old": old, "replacement": replacement, "replacement_runs_workers": flags}), flush=True)
    seen = replacement is not None
    result = {"scenario": "replaced-worker", "old": old, "replacement": replacement, "replacement_seen": seen, "old_runs_workers": flag}
    if a.baseline:
        return baseline_run(ask, a, eid, life, killed, replacement, flags, seen, result)
    if a.hold:
        return hold_run(ask, a, life, killed, listed_at, replacement, flags, seen, result, holders, site, server)
    waited = time.monotonic()
    reported, reported_at = False, None
    while time.monotonic() - waited < a.report_within:
        if reported_since(life, killed):
            reported, reported_at = True, time.time()
            break
        time.sleep(1)
    everything = pane_log(killed - 1)
    lines = [l for l in everything if "Extensions:" in l]
    restarts = restart_lines(lines)
    early = [l for l in restarts if re.search(r"restart \((ping|check|wake|errors)\)", l)
             and (reported_at is None or l[:23] <= stamp(reported_at))]
    named = [l for l in lines if replacement and f"WebKit started {replacement}" in l]
    died = any("restart (died)" in l for l in restarts)
    print(json.dumps({"event": "log", "lines": lines + [l for l in everything if FRESH in l]}), flush=True)
    return summary(reported and seen and len(restarts) <= 3 and died and not early and bool(named), **result, reported=reported,
                   after=round(time.monotonic() - waited, 1), restart_lines=len(restarts), died_restart=died,
                   early_restarts=len(early), names_replacement=bool(named))


def baseline_run(ask, a, eid, life, killed, replacement, flags, seen, result):
    """The person's toolbar popup is open through three restarts: unload closes it and each restart opens it again."""
    heard = False
    time.sleep(a.settle)
    ask({"do": "ext-press", "id": eid})
    time.sleep(3)
    if not ask({"do": "ext-popup-where"}).get("shown"):
        return summary(False, **result, error="the popup did not open")
    for n in range(3):
        print(json.dumps({"event": "force-wake", "n": n + 1, **life("force-wake")}), flush=True)
        waited = time.monotonic()
        while time.monotonic() - waited < a.patience and not heard:
            heard = reported_since(life, killed)
            if replacement is not None:
                flags.append(next((r.get("workers") for r in life("hosts")["census"] if r["pid"] == replacement), "gone"))
            time.sleep(0.5)
    result.update(reported_after_wakes=heard, replacement_runs_workers=sorted({str(f) for f in flags}))
    everything = pane_log(killed - 1)
    print(json.dumps({"event": "log", "lines": everything}), flush=True)
    return summary(seen and not heard, **result)


def row(ask, tab):
    """The bench's row of a tab, empty once it is gone."""
    return next((t for t in ask({"do": "tabs"}).get("tabs", []) if t.get("id") == tab.get("id")), {})


def extension_lines(since):
    return after([l for l in pane_log(since - 1) if "Extensions:" in l], since)


def trouble(lines):
    """What Pane must not do while a tab holds the replacement: restart, restart for want of a tab, or wait unloaded."""
    return restart_lines(lines) + [l for l in lines if "no tab keeps" in l or "loads the extension once it leaves" in l]


def quiet_for(seconds):
    since = time.time()
    time.sleep(seconds)
    return not trouble(extension_lines(since))


def hold_run(ask, a, life, killed, listed_at, replacement, flags, seen, result, holders, site, server):
    """Pages of the extension in tabs keep the replacement up: Pane spends no restart until the hold ends."""
    if not seen:
        return summary(False, **result, error="no replacement appeared")
    woke = False
    while time.time() - killed < 30:
        if a.hold != "frame" and not woke and time.time() - killed >= 10:
            print(json.dumps({"event": "force-wake", **life("force-wake")}), flush=True)
            woke = True
        flags.append(next((r.get("workers") for r in life("hosts")["census"] if r["pid"] == replacement), "gone"))
        time.sleep(0.5)
    before = pane_log(killed - 1)
    extension = [l for l in before if "Extensions:" in l]
    held = [l for l in extension if f"keep {replacement} up" in l]
    wake_held = [l for l in extension if "restart (wake) held" in l]
    index = yab_socket.url(server, "/index.html")
    site_before = row(ask, site) if site else {}
    steady, still_held, quiet = True, True, True
    ended = time.time()
    if a.hold == "close":
        # A tab event while the extension is unloaded: the hold must still count its tab.
        life("unload")
        ask({"do": "select", "id": site.get("id")})
        steady = quiet_for(5)
        life("load")
        ended = time.time()
        for tab in holders:
            ask({"do": "close", "id": tab.get("id")})
    elif a.hold in ("navigate", "switch"):
        ask({"do": "go", "id": holders[0].get("id"), "url": index})
        steady = quiet_for(20)
        # The tab still holds when WebKit starts a second replacement, which Pane must find.
        again = time.time()
        os.kill(replacement, signal.SIGKILL)
        still_held = False
        for _ in range(30):
            if any("still held" in l for l in extension_lines(again)):
                still_held = True
                break
            time.sleep(0.5)
        quiet = not restart_lines(extension_lines(again))
        ended = time.time()
        if a.hold == "navigate":
            ask({"do": "close", "id": holders[0].get("id")})
        else:
            ask({"do": "select", "id": site.get("id")})
    elif a.hold == "sleep":
        slept = ask({"do": "sleep", "id": holders[0].get("id"), "waive": "a bench tab"})
        if not slept.get("asleep"):
            return summary(False, **result, error="the tab did not sleep", said=slept.get("said"))
    elif a.hold == "two":
        ask({"do": "close", "id": holders[0].get("id")})
        time.sleep(15)
        quiet = not restart_lines(extension_lines(ended))
        ask({"do": "close", "id": holders[1].get("id")})
    elif a.hold == "frame":
        ask({"do": "go", "id": site.get("id"), "url": index})
    waited = time.monotonic()
    reported = False
    while time.monotonic() - waited < a.after_hold:
        if reported_since(life, killed):
            reported = True
            break
        flags.append(next((r.get("workers") for r in life("hosts")["census"] if r["pid"] == replacement), "gone"))
        time.sleep(1)
    after_end = round(time.monotonic() - waited, 1)
    unaffected = True
    if a.hold in ("navigate", "switch"):
        now = row(ask, site)
        unaffected = (bool(now) and now.get("view") == site_before.get("view") and not (now.get("hollow") or now.get("asleep") or now.get("loading"))
                      and bool(site_before.get("pid")) and now.get("pid") == site_before.get("pid"))
        result["website_pid"] = [site_before.get("pid"), now.get("pid")]
    if a.hold == "switch":
        # The marked tab is not in front any more, so closing it must change nothing.
        restarts_then = len(restart_lines(extension_lines(killed)))
        ask({"do": "close", "id": holders[0].get("id")})
        time.sleep(15)
        quiet = quiet and len(restart_lines(extension_lines(killed))) == restarts_then
    everything = pane_log(killed - 1)
    lines = [l for l in everything if "Extensions:" in l]
    restarts = restart_lines(lines)
    relaunches = [l for l in everything if FRESH in l and l[:23] > stamp(listed_at)]
    sorted_flags = sorted({str(f) for f in flags})
    until_end = [l for l in lines if l[:23] < stamp(ended)]
    fields = dict(result, held=a.hold, reported=reported, after_end_s=after_end, held_lines=len(held), restart_lines=len(restarts),
                  restarts_before_end=len(restart_lines(until_end)),
                  restarts_after_end=len(restart_lines(after(lines, ended))), webkit_relaunches=len(relaunches),
                  replacement_runs_workers=sorted_flags)
    print(json.dumps({"event": "log", "lines": lines + relaunches}), flush=True)
    wrong = [l for l in restarts if re.search(r"restart \((ping|check|wake|errors)\)", l)]
    if a.hold == "frame":
        frame_held = any("loads the extension once it leaves" in l for l in lines)
        others = [l for l in restarts if "restart (died)" not in l]
        return summary(reported and len(restarts) <= 1 and not others, **fields, frame_held=frame_held)
    died_after = [l for l in after(lines, ended) if "restart (died)" in l]
    closed = any("no tab keeps its replacement up any more" in l for l in lines)
    ok = (reported and held and wake_held and not restart_lines(until_end) and len(died_after) == 1 and closed and quiet
          and steady and still_held and unaffected and len(restarts) <= 3 and not wrong)
    return summary(ok, **fields, closed_line=closed, wake_held=len(wake_held), quiet_after_first=quiet, steady_while_held=steady,
                   still_held_line=still_held, website_unaffected=unaffected)


def foreign_end(ask, a):
    """A website's service-worker process, in the tabs' pool, is not one Pane's end can take."""
    eid = install_fixture(ask, a, "slow-report")
    server = yab_socket.serve_folder(FIXTURES / "website")
    try:
        tab = ask({"do": "open", "url": yab_socket.url(server, "/index.html")})
        for _ in range(60):
            if "registered" in json.dumps(ask({"do": "tabs"})):
                break
            time.sleep(0.5)
        else:
            return summary(False, scenario="foreign-end", error="the website's service worker did not register")
        out = ask({"do": "ext-lifecycle", "id": eid, "step": "end-foreign", "tab": tab.get("id")}, timeout=60)
        pid = out.get("pid")
        time.sleep(2)
        census = ask({"do": "ext-lifecycle", "id": eid, "step": "hosts"})["census"]
        row = next((r for r in census if r["pid"] == pid), None)
        return summary(pid and out.get("ended") is False and row is not None, scenario="foreign-end", pid=pid,
                       ended=out.get("ended"), still_up=row is not None, runs_workers=(row or {}).get("workers"))
    finally:
        server.shutdown()


def orchestrate(a):
    """One world per repeat, through world.sh: the restart budget is fresh each time."""
    results = []
    for n in range(a.repeat):
        args = [a.world_script, a.app, "--", "--scenario", "replaced-worker", "--one", "--repeat", "1",
                "--settle", str(a.settle), "--patience", str(a.patience), "--report-within", str(a.report_within)]
        if a.baseline:
            args.append("--baseline")
        if a.hold:
            args += ["--hold", a.hold]
        out = subprocess.run(args, capture_output=True, text=True, check=False).stdout
        lines = [json.loads(l) for l in out.splitlines() if l.startswith("{")]
        last = next((l for l in reversed(lines) if l.get("event") == "summary"), {"pass": False, "error": "no summary"})
        log = next((l["lines"] for l in reversed(lines) if l.get("event") == "log"), [])
        print(json.dumps({**last, "event": "repeat", "n": n + 1, "log": log}), flush=True)
        results.append(last)
    good = sum(1 for r in results if r.get("pass"))
    key = "reproduced" if a.baseline else "passed"
    return summary(good == len(results), scenario="replaced-worker", baseline=a.baseline, hold=a.hold, repeats=len(results),
                   pane_lines=sum(r.get("pane_lines", 0) for r in results), **{key: good})


def early_close(ask, a):
    eid = install_fixture(ask, a)
    life = lambda step, **kw: ask({"do": "ext-lifecycle", "id": eid, "step": step, **kw}, timeout=90)
    verdicts = []
    for n in range(1, a.repeat + 1):
        started = fresh_start(ask, life, eid)
        print(json.dumps({"event": "worker start", "repeat": n}), flush=True)
        if a.scenario == "failing-wakes":
            return failing_wakes(life, a)
        if a.scenario == "idle-unload":
            verdicts.append({"repeat": n, **idle_unload(life, a)})
            continue
        time.sleep(max(0, a.close_at - (time.monotonic() - started)))
        closed = time.time()
        if not a.no_close:
            print(json.dumps({"event": "close-host", "after": round(time.monotonic() - started, 1), **life("close-host")}), flush=True)
        time.sleep(max(0, min(1, a.first_at - (time.monotonic() - started))))
        print(json.dumps({"event": "hosts after close", **life("hosts")}), flush=True)
        time.sleep(max(0, a.first_at - (time.monotonic() - started)))
        for i, path in enumerate(a.paths.split(",")):
            if i and not a.no_close:
                # Takes the last path's host page down the way WebKit does, for this one.
                closed = time.time()
                life("close-host")
                time.sleep(2)
            verdicts.append({"repeat": n, **take(life, path, a, closed)})
    good = [v for v in verdicts if v["reported"] and v["onConnect"] and v["beside_client"]]
    failed = sorted({v["path"] for v in verdicts if v not in good})
    if a.scenario == "idle-unload" and failed:
        failed = ["idle"]
    return summary(verdicts and len(good) == len(verdicts), verdicts=len(verdicts), reported_beside_client=len(good),
                   fresh_worker_processes=sum(v["fresh_worker_processes"] for v in verdicts), failed_paths=failed)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--world", help="the test world's name (YAB_PROBE); not needed to orchestrate replaced-worker repeats")
    p.add_argument("--app", help="the app world.sh launched, for replaced-worker's per-repeat worlds")
    p.add_argument("--world-script", default=str(Path(__file__).resolve().parent / "world.sh"))
    p.add_argument("--one", action="store_true", help="replaced-worker in this world only, not one world per repeat")
    p.add_argument("--baseline", action="store_true", help="replaced-worker: the popup's restarts instead of Pane's own recovery")
    p.add_argument("--hold", choices=["close", "navigate", "switch", "sleep", "two", "frame"],
                   help="replaced-worker: keep the replacement up with the extension's pages in tabs, then end the hold this way")
    p.add_argument("--after-hold", type=float, default=60, help="seconds the worker has to report once the hold has ended")
    p.add_argument("--report-within", type=float, default=120, help="seconds the fixed worker has to report after the kill")
    p.add_argument("--id")
    p.add_argument("--scenario", choices=["rounds", "early-close", "failing-wakes", "idle-unload", "replaced-worker", "foreign-end"], default="rounds")
    p.add_argument("--close-at", type=float, default=13, help="seconds after the worker starts that its host page is closed")
    p.add_argument("--paths", default="revive,wake,restart")
    p.add_argument("--no-close", action="store_true", help="leave the host page up: the first path lands while it still hosts the starting worker")
    p.add_argument("--first-at", type=float, default=20, help="seconds after the worker starts that the first path runs")
    p.add_argument("--page", default="https://example.com/")
    p.add_argument("--rounds", type=int, default=6)
    p.add_argument("--steps", default="revive,reload,restart,stall-revive")
    p.add_argument("--settle", type=float, default=6)
    p.add_argument("--patience", type=float, default=40, help="seconds a new worker has to report")
    p.add_argument("--fixture", choices=sorted(NAMES), default="slow-report")
    p.add_argument("--repeat", type=int, default=1, help="reruns of early-close or idle-unload, each from a fresh worker start")
    p.add_argument("--stall", type=float, default=12)
    a = p.parse_args()
    global APP
    if a.app:
        APP = Path(a.app)
    if a.scenario == "replaced-worker" and not a.one and a.repeat > 0:
        if not a.app:
            sys.exit("--app is needed to start one world per repeat")
        sys.exit(0 if orchestrate(a) else 1)
    if not a.world:
        sys.exit("--world is required")
    sock = None
    for name in ("Pane", "Yab"):
        candidate = Path.home() / "Library/Application Support" / f"{name} ({a.world})" / "bench.sock"
        if candidate.exists():
            sock = candidate
    if sock is None:
        sys.exit("no bench socket for world " + a.world)
    ask = yab_socket.asker(sock)
    if a.scenario == "replaced-worker":
        sys.exit(0 if replaced_worker(ask, a) else 1)
    if a.scenario == "foreign-end":
        sys.exit(0 if foreign_end(ask, a) else 1)
    if a.scenario != "rounds":
        sys.exit(0 if early_close(ask, a) else 1)
    if not a.id:
        sys.exit("--id is required")

    def worker():
        woke = ask({"do": "ext-lifecycle", "id": a.id, "step": "wake"}, timeout=60)
        # Its own code ran when the shim's listener report (4 s into a start) came from this context.
        for _ in range(int(a.patience * 2)):
            heard = ask({"do": "ext-lifecycle", "id": a.id, "step": "heard"})
            if heard.get("reported"):
                break
            time.sleep(0.5)
        page = ask({"do": "ext-diagnostics", "id": a.id})
        events = heard.get("events", [])
        return {"woke": woke.get("woke", woke.get("error", "no answer")), "reported": heard.get("reported"), "onConnect": "runtime.onConnect" in events, "events": len(events),
                "host_page": bool(page.get("background_url"))}

    tab = ask({"do": "open", "url": a.page})
    tab_id = tab.get("id")

    def worlds():
        ask({"do": "go", "id": tab_id, "url": a.page})
        time.sleep(3)
        found = ask({"do": "ext-worlds", "id": tab_id}).get("worlds", {})
        return {k: v for k, v in found.items() if k.startswith("WebExtension")}

    def trace():
        item = next((x for x in ask({"do": "extensions"}).get("extensions", []) if x.get("id") == a.id), {})
        return [line for line in item.get("reported", []) if "Autofill monitoring" not in line][-12:]

    rows = [{"round": 0, "step": "start", **worker(), "worlds": worlds()}]
    print(json.dumps(rows[-1]), flush=True)
    steps = a.steps.split(",")
    for n in range(1, a.rounds + 1):
        step = steps[(n - 1) % len(steps)]
        began = time.monotonic()
        if step == "revive":
            did = ask({"do": "ext-lifecycle", "id": a.id, "step": "revive"}, timeout=60)
        elif step == "reload":
            ask({"do": "ext-lifecycle", "id": a.id, "step": "unload"}, timeout=60)
            did = ask({"do": "ext-lifecycle", "id": a.id, "step": "load"}, timeout=60)
        elif step == "restart":
            did = ask({"do": "ext-lifecycle", "id": a.id, "step": "restart"}, timeout=60)
        elif step == "stall-revive":
            # The revive lands while the main thread is held, as a watchdog's would.
            ask({"do": "ext-lifecycle", "id": a.id, "step": "revive"}, timeout=60)
            did = ask({"do": "ext-lifecycle", "step": "stall", "seconds": a.stall}, timeout=a.stall + 30)
        else:
            sys.exit("unknown step " + step)
        time.sleep(a.settle)
        row = {"round": n, "step": step, "did": did, "secs": round(time.monotonic() - began, 1), **worker(), "worlds": worlds()}
        if not row["reported"]:
            row["trace"] = trace()
            # Left alone for a minute: whether it ever comes up without a restart.
            time.sleep(60)
            row["later"] = worker()
        rows.append(row)
        print(json.dumps(row), flush=True)
    empty = [r for r in rows if not r["reported"] or not r["onConnect"]]
    stacked = [r for r in rows if any(v > 1 for v in r["worlds"].values())]
    ok = summary(not empty and not stacked, rounds=len(rows), empty_workers=len(empty), stacked_worlds=len(stacked))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
