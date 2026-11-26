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

`--fixture never-idle` (in a world of its own) is a worker whose start outlasts Pane's wait for its
process to leave.

`--scenario idle-unload` closes nothing: it waits for WebKit's own idle unload of the host page,
then takes the wake path and prints the same verdict:

    python3 evals/extension-empty-worker/run.py --world t119 --scenario idle-unload --repeat 2
"""
import argparse
import json
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yab_socket  # noqa: E402


FIXTURES = Path(__file__).resolve().parent / "fixtures"
NAMES = {"slow-report": "Slow Report", "never-idle": "Never Idle"}
FRESH = "creating a new service worker process"
SAID = ("Extensions:", "Created service worker", "registerWorkerClientProcess", "unregisterWorkerClientProcess",
        "WebProcessPool::establishRemoteWorkerContextConnectionToNetworkProcess", "requestTermination", "shutDown")


def stamp(at=None):
    """The unified log's own local-time form, which sorts as text."""
    at = time.time() if at is None else at
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(at)) + f".{int(at % 1 * 1000):03d}"


def pane_log(since):
    """Pane Dev's and WebKit's lines about its worker, from the wall-clock time `since` on."""
    app = Path(__file__).resolve().parents[2] / "build" / "Pane Dev.app"
    said = " OR ".join(f'eventMessage CONTAINS "{m}"' for m in SAID)
    out = subprocess.run(
        ["/usr/bin/log", "show", "--start", stamp(since)[:19], "--predicate",
         f'process == "pane" AND processImagePath CONTAINS "{app}" AND ({said})',
         "--style", "compact"], capture_output=True, text=True, check=False).stdout
    return [line[11:] for line in out.splitlines()[1:] if line[:23] >= stamp(since)]


def placed(lines, since):
    """The last worker WebKit created from `since` on, and the client that registered for one."""
    after = [line for line in lines if line[:12] >= stamp(since)[11:]]
    last = lambda pattern: next((int(m.group(1)) for m in (re.search(pattern, l) for l in reversed(after)) if m), None)
    return last(r"Created service worker \d+ in process PID (\d+)"), last(r"registerWorkerClientProcess.*clientPID=(\d+)")


def failing_wakes(life, a):
    """Five failing wakes in a row: at most three restarts, and one "stopped restarting" line."""
    t = time.time()
    time.sleep(a.settle)
    for n in range(5):
        print(json.dumps({"event": "force-wake", "n": n + 1, **life("force-wake")}), flush=True)
        time.sleep(a.settle)
    lines = [l for l in pane_log(t - 30) if "Extensions:" in l and "restart (" in l]
    print(json.dumps({"event": "log", "restart_lines": len([l for l in lines if "refused" not in l]),
                      "stopped_lines": len([l for l in lines if "stopped restarting" in l]), "lines": lines}), flush=True)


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


def early_close(ask, a):
    name = NAMES[a.fixture]
    listed = lambda: ask({"do": "extensions"}).get("extensions", [])
    ext = next((x for x in listed() if x.get("name") == name), None)
    if not ext:
        ask({"do": "ext-folder", "path": str(FIXTURES / a.fixture), "yes": True}, timeout=60)
    for _ in range(120):
        ext = ext or next((x for x in listed() if x.get("name") == name), None)
        if ext and ask({"do": "ext-diagnostics", "id": ext["id"]}).get("loaded"):
            break
        time.sleep(0.5)
    if not ext:
        sys.exit("the fixture didn't install")
    eid = ext["id"]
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
    print(json.dumps({"event": "summary", "verdicts": len(verdicts), "reported_beside_client": len(good),
                      "fresh_worker_processes": sum(v["fresh_worker_processes"] for v in verdicts)}))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--world", required=True)
    p.add_argument("--id")
    p.add_argument("--scenario", choices=["rounds", "early-close", "failing-wakes", "idle-unload"], default="rounds")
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
    sock = None
    for name in ("Pane", "Yab"):
        candidate = Path.home() / "Library/Application Support" / f"{name} ({a.world})" / "bench.sock"
        if candidate.exists():
            sock = candidate
    if sock is None:
        sys.exit("no bench socket for world " + a.world)
    ask = yab_socket.asker(sock)
    if a.scenario != "rounds":
        return early_close(ask, a)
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
    print(json.dumps({"rounds": len(rows), "empty_workers": len(empty), "stacked_worlds": len(stacked)}))


if __name__ == "__main__":
    main()
