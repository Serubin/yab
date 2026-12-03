#!/usr/bin/env python3
"""Which window an extension's popup opens in, with two browser windows.

Drives a running test world (YAB_PROBE=WORLD): installs a fixture extension from a folder, then
clicks its button and calls action.openPopup() with different windows in front. Prints one JSON
line per case and exits non-zero if any popup opens in the wrong window.

    defaults write net.serubin.pane.test.t138-popup bench -bool true      # before launching it
    defaults write net.serubin.pane.test.t138-popup welcomed -bool true
    python3 -I evals/extension-popup-window/run.py --world t138-popup     # --shots DIR for pictures
"""
import argparse
import json
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yab_socket  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "popup-window"
NAME = "Popup Window"
FRAMES = ([20, 60, 700, 620], [740, 60, 700, 620])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--world", required=True)
    parser.add_argument("--only", help="scenario letters to run, such as ABH")
    parser.add_argument("--shots", help="folder for a picture of scenario A in each window")
    options = parser.parse_args()
    sock = yab_socket.socket_path(options.world)
    if not sock.exists():
        sys.exit("no bench socket for world " + options.world)
    ask = yab_socket.asker(sock)

    def listed():
        return next((x for x in ask({"do": "extensions"}).get("extensions", []) if x.get("name") == NAME), None)

    if not listed():
        ask({"do": "ext-folder", "path": str(FIXTURE), "yes": True}, timeout=60)
    if not yab_socket.wait_for(lambda: (listed() or {}).get("loaded"), 60, 0.5):
        sys.exit("the fixture didn't install")
    ext = listed()["id"]
    ask({"do": "ext-pin", "id": ext, "on": True})

    def browsers():
        return [w["number"] for w in ask({"do": "tearoff", "act": "state"}).get("windows", [])]

    def layout(shown):
        """The sidebar, narrow so the pins have rows of their own and stay without a pointer; or put away."""
        ask({"do": "edge", "shut": not shown})
        ask({"do": "ui", "sideWidth": 180})
        time.sleep(1.5)

    def where():
        return ask({"do": "ext-popup-where"})

    def front(number):
        ask({"do": "front-keys", "window": number})
        time.sleep(0.8)

    def close_popup():
        for _ in range(4):
            state = where()
            if not state["shown"]:
                return
            ask({"do": "ext-press", "id": ext, "window": state["anchor"] or browsers()[0]})
            time.sleep(0.8)
        sys.exit("the popup wouldn't close")

    def press(number=None):
        ask({"do": "ext-press", "id": ext, **({"window": number} if number else {})})

    def judge(expected, source="pin"):
        """What is wrong with the popup that should be up in window `expected`, and what was seen.

        `source`: what it must hang from, the extension's "pin", or "any" where there is none to
        hang from (a small window, the sidebar put away): then the window's top edge will do."""
        up = yab_socket.wait_for(lambda: (lambda s: s if s["shown"] and s["popover"] else None)(where()), 12)
        if not up:
            return ["no popup came up"], {**where(), "windows": ask({"do": "ui", "spaces": True})}
        time.sleep(1)
        seen = where()
        wrong = []
        if not seen["shown"]:
            return ["the popup went away"], seen
        if seen["parent"] != expected:
            wrong.append(f"popup parent is window {seen['parent']}, wanted {expected}")
        if seen["anchor"] != expected and not (source == "any" and not seen["anchor"]):
            wrong.append(f"popup anchor is window {seen['anchor']}, wanted {expected}")
        if source == "pin" and seen["from"] != ext:
            wrong.append(f"popup hangs from {seen['from'] or 'no button'}, wanted the extension's pin")
        if seen["key"] not in (expected, seen["popover"]):
            wrong.append(f"key window is {seen['key']}, wanted {expected} or the popup")
        if not seen["onScreen"]:
            wrong.append("the popup is not on screen")
        said = ask({"do": "ext-popup", "id": ext, "js": "document.visibilityState"})
        seen["visibility"] = said.get("value", said.get("error"))
        if seen["visibility"] != "visible":
            wrong.append(f"popup page visibility is {seen['visibility']}")
        return wrong, seen

    failed = []

    def report(scenario, target, step, wrong, seen):
        line = {"scenario": scenario, "target": target, "step": step, "ok": not wrong, "wrong": wrong, "seen": seen}
        print(json.dumps(line), flush=True)
        if wrong:
            failed.append(line)

    with tempfile.TemporaryDirectory() as folder:
        for name in ("one", "two", "small", "peeked"):
            (Path(folder) / (name + ".html")).write_text(f"<!doctype html><title>{name}</title><h1>{name}</h1>")
        server = yab_socket.serve_folder(folder)
        page = lambda name: yab_socket.url(server, f"/{name}.html")
        try:
            layout(shown=True)
            if len(browsers()) < 2:
                ask({"do": "tearoff", "act": "new"})
            two = browsers()[:2]
            if len(two) < 2:
                sys.exit("no second window")
            tabs = {}
            for number, frame, name in zip(two, FRAMES, ("one", "two")):
                ask({"do": "tearoff", "act": "place", "number": number, "frame": frame})
                opened = ask({"do": "open", "url": page(name), "plain": True, "browserWindowNumber": number})
                tabs[number] = opened.get("id")
                ask({"do": "select", "id": tabs[number], "browserWindowNumber": number})
            time.sleep(2)
            orders = (("older", two[0], two[1]), ("newer", two[1], two[0]))

            def open_popup(number):
                ask({"do": "ext-open-popup", "id": ext, "browserWindowNumber": number})

            def settings(number, on):
                ask({"do": "ui", "settings": on, "browserWindowNumber": number})
                time.sleep(1.5)

            def a(name, target, other):
                for step, number in (("click", target), ("click other", other), ("click again", target)):
                    front(number)
                    press(number)
                    wrong, seen = judge(number)
                    report("A", name, step, wrong, seen)
                    if options.shots and seen.get("popover") and name == "older" and step != "click again":
                        ask({"do": "winshot", "window": number, "path": f"{options.shots}/window-{number}.png"})
                        ask({"do": "winshot", "window": seen["popover"], "path": f"{options.shots}/popup-in-{number}.png"})
                    close_popup()

            def b(name, target, other):
                front(other)
                front(target)
                settings(target, True)
                anchors = ask({"do": "ext-anchors", "id": ext, "resettle": True})
                # The sliders fade out without a pointer, so no door is right; another window's never is.
                wrong = [f"with Settings key the {key} is in window {anchors[key]}, wanted {target}"
                         for key in ("pick", "door") if anchors[key] != target and not (key == "door" and not anchors[key])]
                report("B", name, "anchor with Settings key", wrong, anchors)
                press(target)
                report("B", name, "click", *judge(target))
                close_popup()
                settings(target, False)

            def c(name, target, other):
                front(other)
                front(target)
                open_popup(target)
                report("C", name, "openPopup", *judge(target))
                close_popup()
                front(target)
                settings(target, True)
                open_popup(target)
                wrong, seen = judge(target)
                report("C", name, "openPopup with Settings key", wrong, seen)
                close_popup()
                settings(target, False)
                front(target)
                ask({"do": "float", "action": "app", "how": "away"})
                time.sleep(1.5)
                open_popup(target)
                up = yab_socket.wait_for(lambda: (lambda s: s if s["shown"] and s["popover"] else None)(where()), 12)
                time.sleep(1)
                seen = where()
                wrong = [] if up else ["no popup came up"]
                if up and seen["parent"] != target:
                    wrong.append(f"popup parent is window {seen['parent']}, wanted {target}")
                if seen["active"]:
                    wrong.append("openPopup() took the app to the front")
                report("C", name, "openPopup with the app inactive", wrong, seen)
                ask({"do": "float", "action": "app", "how": "front", "browserWindowNumber": target})
                time.sleep(1)
                close_popup()

            def d(name, target, other):
                front(target)
                ask({"do": "float", "action": "app", "how": "mini", "browserWindowNumber": other})
                time.sleep(2)
                press(target)
                report("D", name, "click with the other minimized", *judge(target))
                close_popup()
                front(target)
                settings(target, True)
                open_popup(target)
                report("D", name, "openPopup, other minimized, Settings key", *judge(target))
                close_popup()
                settings(target, False)
                ask({"do": "float", "action": "app", "how": "unmini", "browserWindowNumber": other})
                time.sleep(2)

            def e(name, target, other):
                front(target)
                ask({"do": "link", "url": page("small")})
                made = yab_socket.wait_for(lambda: ask({"do": "links"}).get("windows"), 10)
                if not made:
                    report("E", name, "small window", ["no small window came up"], {})
                    return
                small = made[-1]["number"]
                time.sleep(2)
                front(small)
                press(small)
                report("E", name, "click in the small window in front", *judge(small, "any"))
                close_popup()
                front(target)
                press(target)
                report("E", name, "click with the small window behind", *judge(target))
                close_popup()
                ask({"do": "link-close"})
                time.sleep(1)

            def f(name, target, other):
                front(target)
                peek = ask({"do": "peek", "act": "open", "url": page("peeked"), "browserWindowNumber": target}).get("peeking")
                time.sleep(2)
                press(target)
                wrong, seen = judge(target)
                if not peek:
                    wrong.append("no peek came up")
                report("F", name, "click with a peek up", wrong, seen)
                close_popup()
                ask({"do": "peek", "act": "close", "browserWindowNumber": target})
                time.sleep(1)

            def g(name, target, other):
                front(other)
                front(target)
                layout(shown=False)
                front(target)
                ask({"do": "ui", "extensions": True})
                time.sleep(1.5)
                listing = ask({"do": "extensions"})
                press()
                wrong, seen = judge(target, "any")
                if not listing["panel"]:
                    wrong.append("the extensions list didn't open")
                report("G", name, "from the list, sidebar put away", wrong, seen)
                if where()["shown"]:
                    press(seen["anchor"] or target)
                    time.sleep(1)
                layout(shown=True)
                close_popup()

            def h(name, target, other):
                front(target)
                press(target)
                wrong, seen = judge(target)
                report("H", name, "first press opens", wrong, seen)
                press(target)
                time.sleep(2)
                seen = where()
                report("H", name, "second press closes", ["the popup stayed up"] if seen["shown"] else [], seen)
                close_popup()

            for letter, run in zip("ABCDEFGH", (a, b, c, d, e, f, g, h)):
                if options.only and letter not in options.only:
                    continue
                for name, target, other in orders:
                    close_popup()
                    run(name, target, other)
        finally:
            ask({"do": "peek", "act": "close"})
            server.shutdown()
    print(f"{len(failed)} failed", file=sys.stderr)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
