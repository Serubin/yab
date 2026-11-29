#!/usr/bin/env python3
"""Which tab and address an extension is given for a page in a peek.

Drives a running test world (YAB_PROBE=WORLD): installs a fixture extension from a folder, opens
a page, peeks at a second one with a password field, and reads what the fixture was told. Exits
non-zero unless everything names the peeked page while it is up, and the opener once it closes.

    defaults write net.serubin.pane.test.t124-peek bench -bool true      # before launching it
    defaults write net.serubin.pane.test.t124-peek welcomed -bool true
    python3 -I evals/peek-extension-identity/run.py --world t124-peek    # Chromium world: add --unfocused
"""
import argparse
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import yab_socket  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "peek-identity"
NAME = "Peek Identity"
PAGES = {
    "opener.html": "<!doctype html><title>Opener</title><h1>Opener</h1>",
    "peeked.html": '<!doctype html><title>Peeked</title><h1>Sign in</h1><input type="password" autofocus>',
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--world", required=True)
    # Chrome has no current window until one is focused, which macOS refuses an app a script launched.
    parser.add_argument("--unfocused", action="store_true", help="judge by every window's active tab, for a Chromium world")
    options = parser.parse_args()
    world = options.world
    sock = yab_socket.socket_path(world)
    if not sock.exists():
        sys.exit("no bench socket for world " + world)
    ask = yab_socket.asker(sock)

    def listed():
        return next((x for x in ask({"do": "extensions"}).get("extensions", []) if x.get("name") == NAME), None)

    if not listed():
        ask({"do": "ext-folder", "path": str(FIXTURE), "yes": True}, timeout=60)
    extension = yab_socket.wait_for(listed, 60, 0.5)
    if not extension:
        sys.exit("the fixture didn't install")
    # A Chromium world never loads WebKit's context: Chrome loads the folder on a pass of its own.
    yab_socket.wait_for(lambda: ask({"do": "ext-diagnostics", "id": extension["id"]}).get("loaded"), 15, 0.5)

    def in_front(answer, url):
        if options.unfocused:
            return answer["activeAnywhere"] == [url]
        return answer["activeURL"] == url

    def told(tab):
        """What the fixture left in a page: its first and latest answers, and any failed asks."""
        said = ask({"do": "eval", "id": tab, "js": "document.documentElement.getAttribute('data-peek-identity')"})
        return json.loads(said["value"]) if isinstance(said.get("value"), str) else {}

    def settled(tab, wanted):
        """The latest answer to a page asked from now on, once it is as wanted or time is up."""
        after, last = told(tab).get("latest", {}).get("seq", 0), [None]

        def check():
            latest = told(tab).get("latest")
            if latest and latest["seq"] > after:
                last[0] = latest
                return wanted(latest)
            return False

        yab_socket.wait_for(check, 15)
        return last[0]

    with tempfile.TemporaryDirectory() as folder:
        for name, text in PAGES.items():
            (Path(folder) / name).write_text(text)
        server = yab_socket.serve_folder(folder)
        opener, peeked = (yab_socket.url(server, "/" + name) for name in PAGES)
        try:
            tab = ask({"do": "open", "url": opener, "plain": True}).get("id")
            ask({"do": "select", "id": tab})
            for _ in range(6):
                if yab_socket.wait_for(lambda: told(tab), 10):
                    break
                # A page open before the extension loaded has no content script.
                ask({"do": "go", "id": tab, "url": opener})
            else:
                sys.exit("the fixture never heard from the opener")
            peek = ask({"do": "peek", "act": "open", "url": peeked}).get("peeking")
            if not peek:
                sys.exit("no peek came up")
            up = settled(peek, lambda a: in_front(a, peeked) and a["senderTabActive"])
            first = told(peek).get("first")
            ask({"do": "peek", "act": "close"})
            closed = settled(tab, lambda a: in_front(a, opener) and a["senderTabActive"])
        finally:
            ask({"do": "peek", "act": "close"})
            server.shutdown()

    wrong = []
    query = "activeAnywhere" if options.unfocused else "activeURL"
    for key in ("contentHref", "senderURL", "senderTabURL"):
        if not up or up[key] != peeked:
            wrong.append(f"peek up: {key} is {up and up[key]}, wanted {peeked}")
    if not up or not in_front(up, peeked):
        wrong.append(f"peek up: {query} is {up and up[query]}, wanted {peeked}")
    if not up or up["senderTabActive"] is not True:
        wrong.append("peek up: sender.tab.active is not true")
    if not options.unfocused and (not up or up["activeID"] != up["senderTabID"]):
        wrong.append("peek up: the active tab is not the peek's own tab")
    # Its first message may beat the peek to the front, but must never be taken for the opener's tab.
    if first and (first["senderTabURL"] == opener or first["senderURL"] == opener):
        wrong.append("the peek's first message was reported as the opener's tab")
    if not closed or not in_front(closed, opener):
        wrong.append(f"peek closed: {query} is {closed and closed[query]}, wanted {opener}")
    print(json.dumps({"judgedBy": query, "opener": opener, "peeked": peeked, "peekUp": up, "peekFirst": first,
                      "afterClose": closed, "wrong": wrong, "ok": not wrong}, indent=2))
    sys.exit(0 if not wrong else 1)


if __name__ == "__main__":
    main()
