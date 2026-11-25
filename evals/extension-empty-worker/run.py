#!/usr/bin/env python3
"""An extension's worker and content worlds across revives, reloads and stalls.

Drives a running test world (YAB_PROBE=WORLD, bench on) that has the
extension installed: each round restarts it one way, then asks whether its
own code ran in the worker (its listener report) and counts its content worlds
in a page.

    python3 evals/extension-empty-worker/run.py --world bw-empty --id ID --rounds 6

`--scenario early-close` loads the slow-report fixture instead and closes its host page
before the worker reports (WebKit's idle unload), then takes each revive path in turn,
printing the recorded hosts and Pane's own log lines after each:

    python3 evals/extension-empty-worker/run.py --world t114 --scenario early-close
"""
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yab_socket  # noqa: E402


FIXTURE = Path(__file__).resolve().parent / "fixtures" / "slow-report"


def pane_log(since):
    """Pane Dev's own lines about its worker workaround, since `since` seconds ago."""
    app = Path(__file__).resolve().parents[2] / "build" / "Pane Dev.app"
    said = " OR ".join(f'eventMessage CONTAINS "{m}"' for m in ("Extensions:", "Created service worker", "registerWorkerClientProcess"))
    out = subprocess.run(
        ["/usr/bin/log", "show", "--last", f"{int(since) + 5}s", "--predicate",
         f'process == "pane" AND processImagePath CONTAINS "{app}" AND ({said})',
         "--style", "compact"], capture_output=True, text=True, check=False).stdout
    return [line[11:] for line in out.splitlines()[1:]]


def failing_wakes(life, a):
    """Five failing wakes in a row: at most three restarts, and one "stopped restarting" line."""
    t = time.monotonic()
    time.sleep(a.settle)
    for n in range(5):
        print(json.dumps({"event": "force-wake", "n": n + 1, **life("force-wake")}), flush=True)
        time.sleep(a.settle)
    lines = [l for l in pane_log(time.monotonic() - t + 30) if "Extensions:" in l and "restart (" in l]
    print(json.dumps({"event": "log", "restart_lines": len([l for l in lines if "refused" not in l]),
                      "stopped_lines": len([l for l in lines if "stopped restarting" in l]), "lines": lines}), flush=True)


def early_close(ask, a):
    listed = lambda: ask({"do": "extensions"}).get("extensions", [])
    ext = next((x for x in listed() if x.get("name") == "Slow Report"), None)
    if not ext:
        ask({"do": "ext-folder", "path": str(FIXTURE), "yes": True}, timeout=60)
    for _ in range(120):
        ext = ext or next((x for x in listed() if x.get("name") == "Slow Report"), None)
        if ext and ask({"do": "ext-diagnostics", "id": ext["id"]}).get("loaded"):
            break
        time.sleep(0.5)
    if not ext:
        sys.exit("the fixture didn't install")
    eid = ext["id"]
    life = lambda step, **kw: ask({"do": "ext-lifecycle", "id": eid, "step": step, **kw}, timeout=90)
    for _ in range(120):
        item = next((x for x in ask({"do": "extensions"}).get("extensions", []) if x["id"] == eid), {})
        if any("worker started" in line for line in item.get("reported", [])):
            break
        time.sleep(0.5)
    if a.scenario == "failing-wakes":
        return failing_wakes(life, a)
    started = time.monotonic()
    time.sleep(max(0, a.close_at - (time.monotonic() - started)))
    if not a.no_close:
        print(json.dumps({"event": "close-host", "after": round(time.monotonic() - started, 1), **life("close-host")}), flush=True)
    time.sleep(1)
    before = life("hosts")
    print(json.dumps({"event": "hosts after close", **before}), flush=True)
    time.sleep(max(0, a.first_at - (time.monotonic() - started)))
    for path in a.paths.split(","):
        t = time.monotonic()
        did = life(path)
        time.sleep(a.settle)
        now = life("hosts")
        print(json.dumps({"event": path, "did": did, "hosts": now, "heard": life("heard"), "log": pane_log(time.monotonic() - t + 30)}), flush=True)
        # Wait for the new worker, then take its host page down the way WebKit does, for the next path.
        time.sleep(a.patience)
        if not a.no_close:
            life("close-host")
            time.sleep(2)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--world", required=True)
    p.add_argument("--id")
    p.add_argument("--scenario", choices=["rounds", "early-close", "failing-wakes"], default="rounds")
    p.add_argument("--close-at", type=float, default=13, help="seconds after the worker starts that its host page is closed")
    p.add_argument("--paths", default="revive,wake,restart")
    p.add_argument("--no-close", action="store_true", help="leave the host page up: the first path lands while it still hosts the starting worker")
    p.add_argument("--first-at", type=float, default=20, help="seconds after the worker starts that the first path runs")
    p.add_argument("--page", default="https://example.com/")
    p.add_argument("--rounds", type=int, default=6)
    p.add_argument("--steps", default="revive,reload,restart,stall-revive")
    p.add_argument("--settle", type=float, default=6)
    p.add_argument("--patience", type=float, default=30)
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
    if a.scenario in ("early-close", "failing-wakes"):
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
