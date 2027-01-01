#!/usr/bin/env python3
"""Ten live event streams and a page beside them, in three browsers (SPEC A43).

    python3 scripts/h2_browser.py SERVER CERT KEY [BROWSER...]

A browser opens six connections to a site and no more, so over HTTP/1.1 the
seventh event stream waits for ever, and so does the page after it. Over
HTTP/2 they are streams of one connection. Each browser is asked twice: with
`--http2`, where all ten must be live, the page must load, and the server
must hold one connection; and without it, the control, where fewer than ten
are live and the page never comes.
"""

import os
import subprocess
import sys

from playwright.sync_api import sync_playwright

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probelib import fail, free_port, launch_browser, phase, server, stamp  # noqa: E402

stamp("h2_browser: FAIL")

SERVER, CERT, KEY = sys.argv[1:4]
NAMES = sys.argv[4:] or ["chromium", "firefox", "webkit"]
STREAMS = 10

PAGE = """async (count) => {
  const beats = Array(count).fill(0), streams = [];
  for (let k = 0; k < count; k++) {
    const s = new EventSource('/events?n=2000&k=' + k);
    s.onmessage = () => beats[k]++;
    streams.push(s);
  }
  await new Promise(r => setTimeout(r, 1500));
  const at = performance.now();
  let page = 'never came';
  try {
    const r = await fetch('/?after', {signal: AbortSignal.timeout(3000)});
    page = await r.text();
  } catch (e) {}
  const ms = Math.round(performance.now() - at);
  const kinds = [...new Set(performance.getEntriesByType('resource').map(e => e.nextHopProtocol))];
  return {live: beats.filter(b => b > 0).length, page, ms, kinds};
}"""


def connections(pid):
    out = subprocess.run(["lsof", "-nP", "-a", "-p", str(pid), "-iTCP", "-sTCP:ESTABLISHED"],
                         capture_output=True, text=True).stdout
    return max(0, len(out.splitlines()) - 1)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    with sync_playwright() as pw:
        for name in NAMES:
            for http2 in (True, False):
                phase("%s, %s" % (name, "--http2" if http2 else "HTTP/1.1"))
                port = free_port()
                argv = [SERVER, "h2_app:asgi", "--app-dir", os.path.join(here, "smoke"),
                        "--host", "127.0.0.1", "--port", str(port),
                        "--tls-cert", CERT, "--tls-key", KEY] + ["--http2"] * http2
                with server(argv, ("127.0.0.1", port)) as proc:
                    browser = launch_browser(getattr(pw, name))
                    page = browser.new_context(ignore_https_errors=True).new_page()
                    page.goto("https://127.0.0.1:%d/" % port)
                    got = page.evaluate(PAGE, STREAMS)
                    held = connections(proc.pid)
                    version = browser.version
                    browser.close()
                print("h2_browser: %s %s, %s: %d of %d streams live, the page %r in %d ms, %d connection(s), %s"
                      % (name, version, "--http2" if http2 else "HTTP/1.1", got["live"], STREAMS,
                         got["page"], got["ms"], held, got["kinds"]), flush=True)
                came = got["page"] == "hello from m0"
                if http2 and not (got["live"] == STREAMS and came and held == 1):
                    fail("%s over HTTP/2 did not hold them all on one connection" % name)
                if not http2 and (got["live"] == STREAMS or came):
                    fail("%s over HTTP/1.1 held them all: the control shows nothing" % name)
    print("h2_browser: OK")


main()
