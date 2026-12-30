"""The application behind `poe smoke-queue-timeout`: two ways to take time,
and a count of the requests that reached it.

  /spin?ms=N    N milliseconds with the GIL held
  /sleep?ms=N   N milliseconds with it released
  /seen         how many of those two have run
"""

import itertools
import time
from urllib.parse import parse_qs

_runs = itertools.count(1)
_seen = [0]


def application(environ, start_response):
    path = environ["PATH_INFO"]
    seconds = float(parse_qs(environ.get("QUERY_STRING", "")).get("ms", ["0"])[0]) / 1000
    if path == "/spin":
        _seen[0] = next(_runs)
        end = time.perf_counter() + seconds
        while time.perf_counter() < end:
            pass
    elif path == "/sleep":
        _seen[0] = next(_runs)
        time.sleep(seconds)
    start_response("200 OK", [("Content-Type", "text/plain")])
    return [b"%d" % _seen[0]]


async def asgi(scope, receive, send):
    """The same server's refusal of a queue timeout wants an ASGI
    application; nothing is ever sent to this one."""
    raise NotImplementedError
