"""The application the HTTP/2 gates serve, as WSGI (`application`) and as ASGI
(`asgi`): each route is one thing a client can check to the octet.

  /              `hello from m0`
  /echo          the body back, its Content-Length in `x-length`
  /length        how many octets the body had
  /big?n=N       N octets, the k-th being k % 251
  /seen          the request as the application was given it, a line a field
  /cookies       two Set-Cookie lines, one with a comma in it
  /long          a header of 40,000 octets
  /none          204, with a Content-Length that must not be sent
  /raise         an exception
  /switch        a 101 nobody asked for
  /slow          one second, then `slow but whole`
  /firehose      50 MB, 64 KB at a time
  /wrote         how many of those chunks the server has let it write
  /hold, /ws     (WSGI) an SSE stream and a WebSocket, approved
  /events?n=N    (ASGI) an SSE stream of N events (10), 50 ms apart
  /listen        (ASGI) waits for its client to leave, and answers nothing
  /late[?text]   0.3 s, then a stream of events, or of text, that ends only
                 when it is told to
  /pieces        five pieces of text, 0.1 s apart; `?listen` (ASGI) stops
                 when its client leaves
  /silent        (ASGI) one piece of text, then nothing until it is told to end
  /left          `waiting heard begun ended`, counted over /listen, /late
                 and /silent
"""

import asyncio
import time
from urllib.parse import parse_qs

CHUNK = bytes(range(256)) * 256
CHUNKS = 800
PATTERN = bytes(range(251))
PIECES = [b"piece %d\n" % k for k in range(5)]
STREAMED = {"": "text/event-stream", "text": "text/plain"}
wrote = [0]
left = {"waiting": 0, "heard": 0, "begun": 0, "ended": 0}


def answer(path, query, body, headers, seen):
    """(status, header fields, body) for every route both sides share."""
    plain = [("Content-Type", "text/plain")]
    if path == "/echo":
        return 200, [("X-Length", headers.get("content-length", "none"))], body
    if path == "/length":
        return 200, plain, b"%d" % len(body)
    if path == "/big":
        n = int(parse_qs(query)["n"][0])
        whole = PATTERN * (n // 251 + 1)
        return 200, [("Content-Type", "application/octet-stream"), ("Content-Length", str(n))], whole[:n]
    if path == "/seen":
        lines = [seen] + ["%s: %s" % field for field in headers.items()]
        return 200, plain, "\n".join(lines).encode()
    if path == "/cookies":
        return 200, [
            ("Set-Cookie", "a=1; Path=/; Expires=Thu, 31 Dec 2037 00:00:00 GMT"),
            ("Set-Cookie", "b=2; HttpOnly"),
        ], b"two"
    if path == "/long":
        return 200, [("X-Long", "abcdefgh" * 5000)], b"long"
    if path == "/none":
        return 204, [("Content-Length", "0")], b""
    if path == "/raise":
        raise RuntimeError("asked to")
    if path == "/switch":
        return 101, [("Upgrade", "websocket"), ("Connection", "Upgrade")], b""
    if path == "/wrote":
        return 200, plain, b"%d" % wrote[0]
    if path == "/left":
        return 200, plain, b"%d %d %d %d" % tuple(left.values())
    return 200, plain, b"hello from m0"


def application(environ, start_response):
    path, query = environ["PATH_INFO"], environ.get("QUERY_STRING", "")
    if path == "/slow":
        time.sleep(1)
        start_response("200 OK", [("Content-Type", "text/plain")])
        return [b"slow but whole"]
    if path == "/firehose":
        start_response("200 OK", [("Content-Type", "application/octet-stream")])
        return _firehose()
    if path == "/late":
        time.sleep(0.3)
        start_response("200 OK", [("Content-Type", STREAMED[query])])
        return _endless()
    if path == "/pieces":
        start_response("200 OK", [("Content-Type", "text/plain")])
        return _pieces()
    if path in ("/hold", "/ws"):
        start_response("200 OK", [
            ("Content-Type", "text/event-stream" if path == "/hold" else "text/plain"),
            ("M0-Hold", "stream" if path == "/hold" else "websocket"),
            ("M0-Channel", "c"),
        ])
        return [b": held\n\n"]
    headers = {
        k[5:].replace("_", "-").lower(): v for k, v in environ.items() if k.startswith("HTTP_")
    }
    if environ.get("CONTENT_LENGTH"):
        headers["content-length"] = environ["CONTENT_LENGTH"]
    seen = "%s %s?%s %s %s" % (
        environ["REQUEST_METHOD"], path, query,
        environ["SERVER_PROTOCOL"].split("/")[1], environ["wsgi.url_scheme"],
    )
    status, fields, body = answer(path, query, environ["wsgi.input"].read(), headers, seen)
    start_response("%d Said" % status, fields)
    return [body]


def _firehose():
    wrote[0] = 0
    for _ in range(CHUNKS):
        yield CHUNK
        wrote[0] += 1


def _pieces():
    for piece in PIECES:
        yield piece
        time.sleep(0.1)


def _endless():
    left["begun"] += 1
    try:
        while True:
            yield b"data: on\n\n"
            time.sleep(0.02)
    finally:
        left["ended"] += 1


async def _leaves(receive):
    while (await receive())["type"] != "http.disconnect":
        pass


async def asgi(scope, receive, send):
    if scope["type"] != "http":
        raise RuntimeError(scope["type"])
    path, query = scope["path"], scope["query_string"].decode()

    async def start(status, fields):
        await send({
            "type": "http.response.start", "status": status,
            "headers": [(k.lower().encode(), v.encode()) for k, v in fields],
        })

    async def part(body, more=True):
        await send({"type": "http.response.body", "body": body, "more_body": more})

    if path == "/firehose":
        await start(200, [])
        wrote[0] = 0
        for _ in range(CHUNKS):
            await part(CHUNK)
            wrote[0] += 1
        return await part(b"", False)
    if path == "/listen":
        left["waiting"] += 1
        await _leaves(receive)
        left["waiting"] -= 1
        left["heard"] += 1
        return
    if path == "/late":
        await asyncio.sleep(0.3)
        left["begun"] += 1
        try:
            await start(200, [("content-type", STREAMED[query])])
            while True:
                await part(b"data: on\n\n")
                await asyncio.sleep(0.02)
        finally:
            left["ended"] += 1
    if path == "/silent":
        left["begun"] += 1
        try:
            await start(200, [("content-type", "text/plain")])
            await part(PIECES[0])
            await asyncio.Event().wait()
        finally:
            left["ended"] += 1
    if path == "/pieces":
        heard = asyncio.ensure_future(_leaves(receive)) if query == "listen" else None
        await start(200, [("content-type", "text/plain")])
        for piece in PIECES:
            if heard and heard.done():
                return
            await part(piece)
            await asyncio.sleep(0.1)
        return await part(b"", False)
    if path == "/events":
        await start(200, [("content-type", "text/event-stream")])
        for i in range(int(parse_qs(query).get("n", ["10"])[0])):
            await part(b"data: %d\n\n" % i)
            await asyncio.sleep(0.05)
        return await part(b"", False)
    body, more = b"", True
    while more:
        message = await receive()
        body += message.get("body", b"")
        more = message.get("more_body", False)
    if path == "/slow":
        await asyncio.sleep(1)
        await start(200, [])
        return await part(b"slow but whole", False)
    headers = {k.decode("latin-1"): v.decode("latin-1") for k, v in scope["headers"]}
    seen = "%s %s?%s %s %s" % (scope["method"], path, query, scope["http_version"], scope["scheme"])
    status, fields, answered = answer(path, query, body, headers, seen)
    await start(status, fields)
    await part(answered, False)
