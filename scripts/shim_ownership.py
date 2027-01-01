"""Deterministic tests for the executor shim's slot-ownership rules.

The shim is a Python program (`packages/m0-wsgi/shim/m0_shim.py`, rendered
into the Mojo constant the binary embeds by `scripts/render_shim.py`), so
its logic can be exercised with no server, no Mojo, no interpreter
embedding and no threads: read the file, `exec` it into a namespace, hand
it a real asyncio loop and a
socketpair for each of the two channels the Mojo loop speaks over, and
drive it exactly as the loop does — 8-byte job datagrams, 9-byte
disconnect tags, 8-byte drain acks. The stand-in for the Mojo side is
`_port`, whose `dispatch` records every event and, for a `('job', slot)`,
calls `spawn` — which is precisely what `ExecutorPort._dispatch` does.

What it pins is the rule the 0.14.0 cycle nearly shipped without: **a
slot's per-slot state in the shim belongs to the slot's CURRENT task, not
to the slot.** The loop recycles a slot the instant it closes a
connection, and the task that owned the previous connection is still alive
for an iteration or two — its cancellation lands at its next await, its
done-callback an iteration later. The failure that produced was a
subscribed stream with no producer: a 30 s client stall against a clean
server log, reproducing 8 of 11 `smoke-asgi` runs under CPU hogs and
vanishing under every instrumentation that added a timer. It was verified
only by an ad-hoc reproducer in a scratchpad; this file is the guard that
was missing.

The rules, each with a test:

* cleanup runs only if the finishing task still owns the slot
  (`_on_task_done`), and it *does* run when it does — the second half is what
  stops "never clean up" from passing as a fix;
* a disconnect is stamped on the owning TASK (`_m0_disconnected`), so a
  lingering task cannot end its successor's stream;
* spawning a WebSocket on a slot clears the previous socket's accept, so the
  successor does not answer a handshake it never accepted;
* every "am I gone" check asks `_task_gone(owner)` about the task that owns
  the connection a send ADDRESSES — stamped, or finished — never about the
  caller. Judged by the caller (the rule until 2026-09-22), a disconnect
  hook's sends to the sockets still connected were refused, and a send kept
  for a client that had gone reached the next client on its recycled slot:
  FastAPI's documented chat room delivered a departed client's messages to
  a stranger (SPEC L20). A send to a gone socket raises
  `ClientDisconnected`; one to a gone stream is a no-op (ASGI 2.3).

Plus the ack clamp: a drain ack names a slot and no generation, so one for
the stream that just ended can land after the next stream on that slot has
seeded its window whole.

    python3 scripts/shim_ownership.py                 # run the tests
    python3 scripts/shim_ownership.py --sabotage      # and prove they bite
    python3 scripts/shim_ownership.py --sabotage-all  # the audit: all x all
    python3 scripts/shim_ownership.py --selftest      # the verdicts can fail

`--sabotage` reverts each rule in the extracted source in turn and insists
that the test WRITTEN for it fails — the repo's "every guard is sabotage-
verified" rule, made permanent instead of remembered. Each entry in
SABOTAGES names its catchers, the test or tests written for its rule, and
only they run, in order: the first to fail proves the rule. A rule that no
named catcher catches is UNPROVEN even when some other test fails, because
a neighbour failing for its own reason is no evidence that this rule is
guarded; the rest of the suite then runs, to say which tests did catch it.
A patch that no longer applies is itself a failure: it means the guarded
line was renamed or deleted, which is the thing this file exists to notice.
So is a catcher that TESTS does not list.

Until 2026-09-29 every test ran against every rule, so the sabotage cost
tests x rules and grew with each rule added: 59 tests against 55 rules,
with the base run, was 3,304 runs, most of each an `asyncio.sleep` settle.
It now costs tests + rules: the base run and one run per rule, a second
catcher running only when the first misses.

`--sabotage-all` is that whole run, kept for audits: every test against
every rule, each rule's failing tests listed, judged by the named catchers
as the default is. It is how the catchers are re-derived when rules
change. CI runs `--sabotage`; `poe test-shim` runs `--selftest` first,
which proves on real rules and real tests, in memory, that a catcher that
does not catch, a catcher TESTS does not list and a patch that does not
apply each fail the run.
"""

import asyncio
import os
import socket
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
SHIM = os.path.join(HERE, os.pardir, "packages", "m0-wsgi", "shim", "m0_shim.py")


def shim_source():
    """The shim's Python, as the binary execs it.

    The `.py` is the source of truth; `scripts/render_shim.py` renders it
    into the Mojo constant `bridge.mojo` embeds, and its `--check` (inside
    `poe check-docs`) proves both that the rendering is current and that
    the literal decodes back to this file byte for byte -- which is what
    makes testing the file here the same as testing the binary's program.
    """
    with open(SHIM, "r", encoding="utf-8") as fh:
        return fh.read()


# --- the harness -----------------------------------------------------------

_TAG_DISCONNECT = 1


class Harness:
    """One shim namespace with a live loop and the loop's two channels."""

    def __init__(self, source):
        self.ns = {}
        exec(compile(source, "m0_shim.py", "exec"), self.ns)
        self.loop = asyncio.new_event_loop()
        self.ns["_loop"] = self.loop
        self.ns["_app"] = self._app
        self.events = []
        self.jobs = []          # behaviour per job datagram, in FIFO order
        self.spawned = 0
        self.ws_sends = []      # every socket's send, in accept order
        self.http_sends = []    # every stored stream's send
        self.cleanups = []      # disconnect codes an app's cleanup saw
        self.second_receive = []  # what a receive() after the disconnect got
        self.release = asyncio.Event()  # lets a background task finish
        self.gate = asyncio.Event()     # lets a `gatedsized` body go
        self.bg_done = False
        self.http_receives = []  # every stored stream's receive
        self.bg_receive = []     # what a receive() after the response got
        self.heard = []          # (task, type): what a parked listener heard
        self.head_receive = []   # what a receive() after a streamed HEAD got
        self.head_finished = False  # the streamed HEAD's app ran to its end
        self.head_task = None    # a HEAD application's own task
        self.linger_cancels = 0  # cancels a lingering stream task saw
        self.ws_log = []         # a /ws/log socket's messages and disconnect
        self.forever_ended = False  # the endless background task's finally ran
        self.slowbg_done = False    # a short background task finished
        self.latebg_done = False    # background work begun inside the drain
        self.flush_stops = False    # flush() reports the drain begun (inverted)
        self.flushes = 0            # flushes the shim has run
        self.overrun_errors = []    # what an overrunning stream's send raised
        self.drain_steps = 0        # the inverted drain's steps taken
        self.drain_finished = False  # the inverted drain's tail ran
        self.unread = None          # the chunk channel's bytes, once `stall`ed
        self.ns["_port"] = self
        self.ns["set_scope_base"]("testhost", 8088)

        self.submit_r, self.submit_w = socket.socketpair(
            socket.AF_UNIX, socket.SOCK_DGRAM)
        self.ack_r, self.ack_w = socket.socketpair(
            socket.AF_UNIX, socket.SOCK_DGRAM)
        for s in (self.submit_r, self.submit_w, self.ack_r, self.ack_w):
            s.setblocking(False)
        self.ns["asgi_executor_init"](self.submit_r.fileno(),
                                      self.ack_r.fileno())

    # --- the Mojo side's stand-in (ExecutorPort) ---------------------------

    def dispatch(self, ev):
        self.events.append(ev)
        if self.unread is not None and ev[0] in ("stream_chunk", "ws_send"):
            self.unread += len(ev[-1])
        if ev[0] == "job":
            slot = ev[1]
            if slot < 0:
                return True
            behaviour = self.jobs.pop(0)
            if behaviour.startswith("ws"):
                path = {"wsflood": "/ws/flood", "wshold": "/ws/hold",
                        "wsnoanswer": "/ws/noanswer", "wschat": "/ws/chat",
                        "wskeep": "/ws/keep", "wsquick": "/ws/quick",
                        "wsexcept": "/ws/except", "wsblocked": "/ws/blocked",
                        "wslog": "/ws/log",
                        "wsboom": "/ws/boom", "wsescape": "/ws/escape",
                        "wsclosehold": "/ws/closehold",
                        "wsclosewait": "/ws/closewait",
                        "wsclosetwice": "/ws/closetwice",
                        "wscloserecv": "/ws/closerecv",
                        }.get(behaviour, "/ws")
                self.ns["spawn_ws"](slot, path, b"", "HTTP/1.1", [])
            else:
                # The finished scope, as the bridge's `_build_scope` hands
                # it over: the template's invariant half plus the eight
                # per-request keys.
                scope = dict(self.ns["_scope_base"])
                scope.update({
                    "method": "HEAD" if behaviour.startswith("head") else "GET",
                    "path": "/", "raw_path": b"/",
                    "query_string": ("b=%s" % behaviour).encode(),
                    "http_version": "1.1", "headers": [], "client": None,
                    "state": dict(self.ns["_lifespan_state"]),
                })
                self.ns["spawn"](slot, scope, b"")
            self.spawned += 1
        return False

    def queued(self):
        # What the loop has not read: nothing, unless a test has stopped it
        # (`stall`).
        return self.unread or 0

    def marks(self):
        # One worker: nothing stamps accept sharing's page.
        return False

    def flush(self):
        # True once the drain has begun, which only the inverted port says.
        self.flushes += 1
        return self.flush_stops

    # The inverted port's other three, for `run_forever_inverted`: a pass
    # that never reports the stop, and a drain with nothing left in it.
    def pass_(self):
        return False

    def drain_step(self):
        self.drain_steps += 1
        return True

    def drain_finish(self):
        self.drain_finished = True

    # --- the application ---------------------------------------------------

    TINY_PIECES = 500
    WS_FLOOD_FRAMES = 100
    WS_FLOOD_SIZE = 4096

    async def _app(self, scope, receive, send):
        if scope["type"] == "websocket":
            if scope["path"] == "/ws/noanswer":
                # Returns without ever answering the handshake: the shim's
                # `finally` must resolve the held 101 as a reject.
                return
            await send({"type": "websocket.accept"})
            if scope["path"] == "/ws/chat":
                # A chat room's disconnect hook: when this client leaves,
                # tell every other socket. The hook runs on THIS task, whose
                # client has gone, and in a `finally`, so it runs whether
                # the server delivers the disconnect or cancels
                # (FastHTML's `disconn` shape).
                me = len(self.ws_sends)
                self.ws_sends.append(send)
                try:
                    while (await receive())["type"] != "websocket.disconnect":
                        pass
                finally:
                    self.ws_sends[me] = None
                    for other in self.ws_sends:
                        if other is not None:
                            try:
                                await other({"type": "websocket.send",
                                             "bytes": b"left:%d" % me})
                            except Exception:
                                pass
                return
            if scope["path"] == "/ws/keep":
                # An app that keeps every socket's send and never prunes:
                # the shape that leaked another client's messages.
                self.ws_sends.append(send)
                while (await receive())["type"] != "websocket.disconnect":
                    pass
                return
            if scope["path"] == "/ws/quick":
                self.ws_sends.append(send)
                return
            if scope["path"] == "/ws/log":
                # Records what it receives, in order, to its disconnect.
                while True:
                    msg = await receive()
                    if msg["type"] == "websocket.disconnect":
                        self.ws_log.append(("disc", msg.get("code")))
                        return
                    if msg["type"] == "websocket.receive":
                        self.ws_log.append(("msg", msg.get("text")))
            if scope["path"] == "/ws/except":
                # FastAPI's documented shape: the cleanup is AFTER the
                # receive loop (`except WebSocketDisconnect:`), not in a
                # finally, so a cancellation skips it.
                while True:
                    msg = await receive()
                    if msg["type"] == "websocket.disconnect":
                        break
                self.cleanups.append(msg.get("code"))
                again = await receive()
                self.second_receive.append(again["type"])
                return
            if scope["path"] == "/ws/blocked":
                # Forwards from somewhere else and never calls receive():
                # nothing can tell it the client has gone until it sends.
                await asyncio.Event().wait()
            if scope["path"] == "/ws/boom":
                raise RuntimeError("ws kaboom")
            if scope["path"] == "/ws/closehold":
                # Closes its own socket, keeps its send, and stays alive
                # without receiving. The loop tells the executor nothing
                # about a socket the APPLICATION closed: its close frame
                # ends the subscription before the connection closes.
                self.ws_sends.append(send)
                await send({"type": "websocket.close", "code": 1000})
                await asyncio.Event().wait()
            if scope["path"] == "/ws/closewait":
                await send({"type": "websocket.close", "code": 1000})
                await asyncio.sleep(0.05)
                return
            if scope["path"] == "/ws/closetwice":
                await send({"type": "websocket.close", "code": 1000})
                await send({"type": "websocket.close", "code": 1000})
                return
            if scope["path"] == "/ws/closerecv":
                # After its own close an app waits for the client's reply:
                # uvicorn answers it with websocket.disconnect.
                await send({"type": "websocket.close", "code": 1000})
                msg = await receive()
                if msg["type"] == "websocket.connect":
                    # The handshake's own message, which these apps skip.
                    msg = await receive()
                self.second_receive.append(msg["type"])
                return
            if scope["path"] == "/ws/escape":
                # Push-only, and it lets the disconnect signal escape.
                while True:
                    await send({"type": "websocket.send", "text": "tick"})
                    await asyncio.sleep(0.005)
            if scope["path"] == "/ws/hold":
                # Stay inside the accepted socket until cancelled, so a
                # recycle can land while this task is still alive.
                await asyncio.Event().wait()
            if scope["path"] == "/ws/flood":
                for _ in range(self.WS_FLOOD_FRAMES):
                    await send({"type": "websocket.send",
                                "bytes": b"x" * self.WS_FLOOD_SIZE})
                await send({"type": "websocket.close", "code": 1000})
            return
        q = dict(p.split("=", 1) for p in
                 scope["query_string"].decode().split("&") if p)
        behaviour = q.get("b", "hold")
        if behaviour == "failbefore":
            raise KeyError("kaboom before")
        if behaviour == "leftover":
            # Returns WITHOUT answering and leaves a task that answers
            # later -- an ASGI violation whose late answer must reach
            # nobody, the slot's next request least of all.
            async def late():
                await asyncio.sleep(0.02)
                await send({"type": "http.response.start", "status": 200,
                            "headers": []})
                await send({"type": "http.response.body", "body": b"LATE",
                            "more_body": False})
            asyncio.get_running_loop().create_task(late())
            return
        if behaviour in ("swallow", "swallowlate", "latebg"):
            # Background work after an answered response: `latebg` waits
            # for the test's release, then works 50 ms; `swallow` swallows
            # ONE cancellation and keeps going for 0.3 s; `swallowlate`
            # has not answered yet, swallows its cancellation, and answers
            # 0.2 s later -- a task the drain leaves behind that finishes
            # afterwards (the tests shrink _CANCEL_GRACE below that).
            if behaviour != "swallowlate":
                await send({"type": "http.response.start", "status": 200,
                            "headers": []})
                await send({"type": "http.response.body", "body": b"ok",
                            "more_body": False})
            if behaviour == "latebg":
                await self.release.wait()
                await asyncio.sleep(0.05)
                self.latebg_done = True
                return
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                pass
            await asyncio.sleep(0.2 if behaviour == "swallowlate" else 0.3)
            if behaviour == "swallowlate":
                await send({"type": "http.response.start", "status": 200,
                            "headers": []})
                await send({"type": "http.response.body", "body": b"late",
                            "more_body": False})
            return
        if behaviour in ("forever", "slowbg"):
            # Answered, then background work: endless, or a short job that
            # must be allowed to finish inside the drain's grace.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"ok",
                        "more_body": False})
            if behaviour == "slowbg":
                await asyncio.sleep(0.02)
                self.slowbg_done = True
                return
            try:
                while True:
                    await asyncio.sleep(0.01)
            finally:
                self.forever_ended = True
        if behaviour == "linger":
            # A stream that outlives its disconnect: its cleanup swallows
            # the first cancel (a finally doing slow work), and counts
            # every cancel it is sent.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"x" * 64,
                        "more_body": True})
            while True:
                try:
                    await asyncio.Event().wait()
                except asyncio.CancelledError:
                    self.linger_cancels += 1
                    if self.linger_cancels > 1:
                        raise
        if behaviour == "longpoll":
            # Parked in receive() before answering: its disconnect arrives
            # there, and nothing else of it is a stream. What it heard is
            # recorded against its task.
            await receive()
            msg = await receive()
            self.heard.append((asyncio.current_task(), msg["type"]))
            return
        if behaviour == "noanswer":
            # Broken: it ends without a response, and asked nobody why.
            return
        if behaviour == "lateask":
            # Busy when its client left, it asks afterwards, and then ends
            # without a response.
            await receive()
            await self.gate.wait()
            msg = await receive()
            self.heard.append((asyncio.current_task(), msg["type"]))
            return
        if behaviour == "listen":
            # Starlette's StreamingResponse under ASGI 2.3, the version this
            # server advertises: a stream, and a listener parked in
            # receive() whose first http.disconnect ends it. What the
            # listener heard is recorded against the task that heard it.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"x" * 64,
                        "more_body": True})
            await receive()  # the request's own body
            msg = await receive()
            self.heard.append((asyncio.current_task(), msg["type"]))
            return
        if behaviour == "silent":
            # A stream nobody has written to: its head, then a listener
            # parked in receive() (SPEC L40).
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await receive()  # the request's own body
            await receive()  # parked: a disconnect cancels the stream
            return
        if behaviour == "lateraise":
            # A head, a wait, then an error where the body would be.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await asyncio.sleep(0.01)
            raise ValueError("kaboom after the head")
        if behaviour == "badhead":
            # A head the shim cannot read (a header that is not a pair),
            # and its body a moment later.
            await send({"type": "http.response.start", "status": 200,
                        "headers": [(b"x-broken",)]})
            await asyncio.sleep(0.01)
            await send({"type": "http.response.body", "body": b"late"})
            return
        if behaviour == "overrun":
            # Declares 4 bytes, streams them, then goes on past them.
            await send({"type": "http.response.start", "status": 200,
                        "headers": [(b"Content-Length", b"4")]})
            await send({"type": "http.response.body", "body": b"abcd",
                        "more_body": True})
            try:
                await send({"type": "http.response.body", "body": b"efgh",
                            "more_body": True})
            except RuntimeError as exc:
                self.overrun_errors.append(str(exc))
                raise
            await send({"type": "http.response.body", "body": b""})
            return
        if behaviour in ("latebody", "latesized"):
            # A head, a wait, then the one body, and no receive() at all.
            # `latesized` declares the body's length, as FileResponse does.
            await send({"type": "http.response.start", "status": 200,
                        "headers": [(b"Content-Length", b"4")]
                        if behaviour == "latesized" else []})
            await asyncio.sleep(0.01)
            await send({"type": "http.response.body", "body": b"late",
                        "more_body": False})
            return
        if behaviour == "gatedsized":
            # `latesized` with its wait under the test's control: the body
            # goes when the test opens the gate, never on a clock, so the
            # test can do its own steps between the head and the body
            # however long the runner takes over them.
            await send({"type": "http.response.start", "status": 200,
                        "headers": [(b"Content-Length", b"4")]})
            await self.gate.wait()
            await send({"type": "http.response.body", "body": b"late",
                        "more_body": False})
            return
        if behaviour == "gatedstream":
            # A stream that never listens: one piece, and the rest of it
            # when the test opens the gate.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"first",
                        "more_body": True})
            await self.gate.wait()
            await send({"type": "http.response.body", "body": b"last",
                        "more_body": False})
            return
        if behaviour == "bodyfirst":
            # A body before its start, the error caught, then a proper
            # answer: only the proper answer may reach the client.
            try:
                await send({"type": "http.response.body", "body": b"stray",
                            "more_body": False})
            except RuntimeError:
                pass
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"ok",
                        "more_body": False})
            return
        if behaviour in ("twice", "bgreceive", "bgclientdisc"):
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"first",
                        "more_body": False})
            if behaviour == "twice":
                await send({"type": "http.response.body", "body": b"second",
                            "more_body": False})
            if behaviour == "bgreceive":
                await receive()             # the request's own body
                msg = await receive()       # after the response is answered
                self.bg_receive.append(msg["type"])
            if behaviour == "bgclientdisc":
                raise self.ns["ClientDisconnected"]()
            return
        if behaviour == "finallyend":
            # Ends its stream from a finally: after a disconnect, that
            # final body arrives on a task the loop has already let go of.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"x" * 64,
                        "more_body": True})
            try:
                await asyncio.Event().wait()
            finally:
                await send({"type": "http.response.body", "body": b"",
                            "more_body": False})
        if behaviour == "slowclean":
            # A push hub's stream whose cleanup is slow: it keeps its send
            # for the hub, and the cancellation its client's departure sends
            # runs a finally that waits for the test's release. Its task
            # runs on, its client gone, for as long as the test says.
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"hello",
                        "more_body": True})
            self.http_sends.append(send)
            try:
                await asyncio.Event().wait()
            finally:
                await self.release.wait()
        if behaviour in ("background", "plain", "failafter"):
            status = 500 if behaviour == "failafter" else 200
            await send({"type": "http.response.start", "status": status,
                        "headers": []})
            body = {"background": b"answered", "plain": b"plain",
                    "failafter": b"app error page"}[behaviour]
            await send({"type": "http.response.body", "body": body,
                        "more_body": False})
            if behaviour == "background":
                # Starlette's shape: a response's background tasks run
                # after its final body, inside the same call.
                await self.release.wait()
                self.bg_done = True
            if behaviour == "failafter":
                # ServerErrorMiddleware's shape: a finished 500, then the
                # re-raise of the error it was for.
                raise ValueError("kaboom after body")
            return
        if behaviour == "headlisten":
            # Starlette's StreamingResponse under ASGI 2.3: a listener parked
            # in receive() from before the first body, beside a task that
            # produces an endless body; the listener's disconnect cancels the
            # body, and the response's background work would run after.
            self.head_task = asyncio.current_task()
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})

            async def body():
                while True:
                    await send({"type": "http.response.body",
                                "body": b"x" * 64, "more_body": True})
                    await asyncio.sleep(0.001)
            producer = asyncio.get_running_loop().create_task(body())
            await receive()  # the request's own body
            self.head_receive.append((await receive())["type"])
            producer.cancel()
            self.head_finished = True
            return
        if behaviour == "headforever":
            # asgi_bare's /stream-forever: an endless body and no receive()
            # at all, so nothing can tell it that its response is over.
            self.head_task = asyncio.current_task()
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            while True:
                await send({"type": "http.response.body", "body": b"x" * 64,
                            "more_body": True})
                await asyncio.sleep(0.001)
        if behaviour in ("headstream", "stream204"):
            # A streaming application answering a HEAD as it answers a GET,
            # as Starlette's StreamingResponse does -- or streaming into a
            # status that has no content: a head, three streamed pieces and
            # a final body, then what receive() says afterwards.
            status, head = 200, [(b"content-type", b"text/plain")]
            if behaviour == "stream204":
                status, head = 204, []
            await send({"type": "http.response.start", "status": status,
                        "headers": head})
            for _ in range(3):
                await send({"type": "http.response.body", "body": b"x" * 64,
                            "more_body": True})
            await send({"type": "http.response.body", "body": b"",
                        "more_body": False})
            await receive()  # the request's own body
            self.head_receive.append((await receive())["type"])
            self.head_finished = True
            return
        if behaviour == "streambg":
            await send({"type": "http.response.start", "status": 200,
                        "headers": []})
            await send({"type": "http.response.body", "body": b"x" * 64,
                        "more_body": True})
            await send({"type": "http.response.body", "body": b"",
                        "more_body": False})
            await self.release.wait()
            self.bg_done = True
            return
        await send({"type": "http.response.start", "status": 200,
                    "headers": []})
        if behaviour == "storehold":
            # A push hub: keep the stream's send for later, then hold.
            await send({"type": "http.response.body", "body": b"hello",
                        "more_body": True})
            self.http_sends.append(send)
            self.http_receives.append(receive)
            await asyncio.Event().wait()
        if behaviour.startswith("child"):
            # Starlette's shape: the body is produced by a task that is
            # not the request task (anyio task group there, a bare
            # create_task here -- what matters is current_task() differs).
            async def body():
                await send({"type": "http.response.body", "body": b"x" * 64,
                            "more_body": True})
                if behaviour == "childfinish":
                    await send({"type": "http.response.body", "body": b"",
                                "more_body": False})
                else:
                    await asyncio.Event().wait()
            await asyncio.create_task(body())
            return
        if behaviour == "tiny":
            # A body yielded in small pieces with no await between them:
            # rows of an export, say. Every send has room, so nothing
            # suspends the task but the server.
            for _ in range(Harness.TINY_PIECES):
                await send({"type": "http.response.body", "body": b"x" * 100,
                            "more_body": True})
            await send({"type": "http.response.body", "body": b"",
                        "more_body": False})
            return
        size = 1024
        if behaviour.startswith("bytes"):
            size = int(behaviour[len("bytes"):])
        await send({"type": "http.response.body", "body": b"x" * size,
                    "more_body": True})
        if behaviour == "finish":
            await send({"type": "http.response.body", "body": b"y" * 16,
                        "more_body": False})
            return
        if behaviour == "slow":
            # The successor has to still be RUNNING when the previous
            # task's done-callback fires an iteration or two later --
            # that callback is the thing under test. A stream that
            # finishes inside its first step never meets it.
            for _ in range(4):
                await asyncio.sleep(0.005)
                await send({"type": "http.response.body", "body": b"z" * 64,
                            "more_body": True})
            await send({"type": "http.response.body", "body": b"",
                        "more_body": False})
            return
        # `hold`/`bytesN`: stay in the stream until something cancels us.
        await asyncio.Event().wait()

    # --- driving the loop --------------------------------------------------

    def job(self, slot, behaviour="hold"):
        self.jobs.append(behaviour)
        self.submit_w.send(int(slot).to_bytes(8, "little", signed=True))

    def ws_message(self, slot, text):
        """An inbound text message, as the loop's handler tags it."""
        self.submit_w.send(
            bytes([2]) + int(slot).to_bytes(8, "little", signed=True)
            + bytes([1]) + text.encode())

    def disconnect(self, slot, code=0):
        """The loop's disconnect tag; `code`, when given, is a WebSocket's
        close code in the tag's 11-byte shape (SPEC L28)."""
        self.submit_w.send(
            bytes([_TAG_DISCONNECT])
            + int(slot).to_bytes(8, "little", signed=True)
            + (int(code).to_bytes(2, "little") if code else b""))

    def ack(self, slot, nbytes):
        self.ack_w.send(int(slot).to_bytes(4, "little")
                        + int(nbytes).to_bytes(4, "little"))

    def stall(self):
        """The loop stops reading the chunk channel, until `read`."""
        self.unread = 0

    def read(self):
        """The loop reads the whole channel and acks nothing: what it took
        was for clients that are not reading."""
        self.unread = 0

    def settle(self, passes=60):
        """Run the loop long enough for every reader, task step and
        done-callback queued so far to have run. Each pass is a real
        selector poll, which is what delivers the channel datagrams."""
        async def _spin():
            for _ in range(passes):
                await asyncio.sleep(0.001)
        self.loop.run_until_complete(_spin())

    def run(self, coro):
        """Run one coroutine to completion on the harness loop."""
        return self.loop.run_until_complete(coro)

    def pill(self):
        """The loop's shutdown: an 8-byte job for slot -1."""
        self.submit_w.send((-1).to_bytes(8, "little", signed=True))

    def run_until_stopped(self, timeout):
        """Run the loop until the shim stops it; False if `timeout` ran
        out first."""
        fired = []

        def expire():
            fired.append(True)
            self.loop.stop()

        handle = self.loop.call_later(timeout, expire)
        self.loop.run_forever()
        handle.cancel()
        return not fired

    async def foreign(self, send, message):
        """Call a connection's `send` from a task that is NOT that
        connection's: a background task, another request, a hub. Returns
        "returned", or the name of what it raised."""
        async def call():
            try:
                await send(message)
                return "returned"
            except BaseException as exc:  # noqa: BLE001 - it is the datum
                return type(exc).__name__
        return await asyncio.get_running_loop().create_task(call())

    def close(self):
        for t in list(self.ns["_exec_tasks"]):
            t.cancel()
        self.settle(passes=10)
        self.loop.close()
        for s in (self.submit_r, self.submit_w, self.ack_r, self.ack_w):
            s.close()

    # --- reading the record ------------------------------------------------

    def kinds(self, slot):
        return [e[0] for e in self.events
                if len(e) > 1 and e[1] == slot and e[0] != "job"]


# --- the tests -------------------------------------------------------------
#
# Each takes a Harness and raises AssertionError on failure.


def _recycle(h, first="bytes32768", second="slow"):
    """The shape of the bug: a stream on a slot, the loop closing it, and
    the NEXT connection landing on the same slot in the same event batch —
    which is exactly how the loop behaves, since it recycles a slot the
    instant it closes one and batches its submits."""
    h.job(0, first)
    h.settle()
    assert h.kinds(0)[:1] == ["stream_start"], (
        "the first request did not start a stream: %r" % (h.kinds(0),))
    mark = len(h.events)
    # One batch: the disconnect for the old connection and the job for the
    # new one, read by a single `_on_submit` callback, in FIFO order.
    h.disconnect(0)
    h.job(0, second)
    h.settle()
    return mark


def test_a_stale_task_does_not_wipe_its_successors_slot_state(h):
    """`_task_done` cleans up only if the finishing task still owns the slot.

    The shipped bug: the previous connection's task finishing a couple of
    iterations late wiped the live task's credit window and event, and the
    live stream then failed on a KeyError inside `_emit` — after its head
    had gone out, so the client saw a truncated body or a stall."""
    _recycle(h)
    # The successor ran to completion, which it cannot do with its credit
    # window pulled out from under it.
    assert h.kinds(0).count("stream_start") == 2, (
        "expected two streams on the slot, got %r" % (h.kinds(0),))
    assert "stream_end" in h.kinds(0), (
        "the successor's stream never ended cleanly: %r" % (h.kinds(0),))
    for ev in h.events:
        if ev[0] in ("err", "stream_note"):
            raise AssertionError(
                "the successor's stream raised: %r" % (ev,))


def test_a_finished_owner_does_clean_its_slot(h):
    """The converse, and the reason the test above cannot be satisfied by
    simply never cleaning up: an owner that finishes MUST release the
    slot's state."""
    h.job(0, "finish")
    h.settle()
    assert "stream_end" in h.kinds(0), (
        "the stream did not end: %r" % (h.kinds(0),))
    for name in ("_exec_credits", "_exec_credit_evts", "_exec_stream_tasks",
                 "_exec_slot_task"):
        assert 0 not in h.ns[name], (
            "%s still holds slot 0 after its owner finished" % name)


def test_a_disconnected_owner_does_clean_its_slot(h):
    """`_on_task_done` runs `_exec_cleanup_slot` when the finishing task
    still owns the slot.

    The test above holds the rule for a response answered at its final
    body, which ends in `_Cycle.done`. A stream whose client leaves and a
    socket end in `_on_task_done`, and there only the owner record's
    release had a test (the child-task test's last assertions). Without
    the cleanup, a finished stream's credit window, event and stream task,
    and a finished socket's window, event and inbox, stayed on the slot
    after its connection had ended. The owner record is not checked here;
    that is the child-task test's."""
    tables = ("_exec_credits", "_exec_credit_evts", "_exec_disconnects",
              "_exec_stream_tasks", "_exec_ws_inbox")
    for slot, behaviour, began, what in ((0, "bytes1024", "stream_start",
                                          "stream"),
                                         (1, "wskeep", "ws_accept", "socket")):
        h.job(slot, behaviour)
        h.settle()
        assert began in h.kinds(slot), (
            "the %s did not begin: %r" % (what, h.kinds(slot)))
        owner = h.ns["_exec_slot_task"][slot]
        h.disconnect(slot)
        h.settle()
        assert owner.done(), "the %s outlived its disconnect" % what
        left = [name for name in tables if slot in h.ns[name]]
        assert not left, (
            "a disconnected %s's slot still holds %s after its owner "
            "finished" % (what, ", ".join(left)))


def test_a_lingering_task_does_not_end_its_successors_stream(h):
    """A disconnect is stamped on the TASK, so the old task's `finally`
    stays quiet even though the slot's mark was cleared for the successor.

    Left on the slot, the old task saw "not gone" (the successor's spawn
    had cleared the mark) and sent an end-of-stream for the slot — under
    the successor's generation. The loop unsubscribed a stream whose
    producer was still running: no more bytes, no close, a 30 s stall."""
    mark = _recycle(h)
    kinds = [e[0] for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert "stream_start" in kinds, (
        "the successor never started: %r" % (kinds,))
    # After the disconnect there is exactly ONE end-shaped event on this
    # slot -- the successor's own, last. The disconnected task must emit
    # none: `_task_gone` is true for it whatever the slot's mark now says,
    # because the mark it carries is its own. A second one here is the old
    # task ending its successor's stream, which the loop reads as
    # end-of-stream and answers by unsubscribing a stream whose producer
    # is still running.
    ends = [i for i, k in enumerate(kinds)
            if k in ("stream_end", "stream_abort")]
    assert ends, "the successor's stream never ended: %r" % (kinds,)
    assert len(ends) == 1, (
        "%d end-shaped events after the disconnect: the task that no "
        "longer owns the slot ended its successor's stream: %r"
        % (len(ends), kinds))
    assert ends[0] == len(kinds) - 1, (
        "the successor's stream was ended before its last chunk: %r"
        % (kinds,))


def test_a_successor_does_not_inherit_its_predecessors_disconnect(h):
    """The successor must not inherit the disconnect that closed the
    connection before it. Inherited, its first credit wait raises CancelledError and
    its `finally` skips the end signal entirely — a subscribed stream with
    no producer, which is the stall from the other direction."""
    mark = _recycle(h)
    after = [e[0] for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert "stream_end" in after, (
        "the successor did not end its stream cleanly — it inherited the "
        "previous connection's disconnect: %r" % (after,))
    assert "stream_abort" not in after, (
        "the successor aborted rather than ended: %r" % (after,))


def test_a_stale_ack_cannot_inflate_the_successors_window(h):
    """A drain ack names a slot and no generation.

    The loop acks bytes it has flushed for the stream that was on the slot;
    if the connection closes and the next one lands on the same slot before
    that ack is read, the credit belongs to a stream that no longer exists.
    Added, it lets the new stream have more than one window of bytes out,
    and the loop's outbox for it holds one: the frame past it is refused
    and the connection ended."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    h.job(0, "bytes%d" % (window // 2))
    h.settle()
    h.disconnect(0)
    h.job(0, "hold")
    h.settle()
    assert 0 in h.ns["_exec_credits"], "the successor is not streaming"
    # The old connection's ack, arriving late.
    h.ack(0, window // 2)
    h.settle()
    assert h.ns["_exec_credits"][0] <= window, (
        "a stale ack inflated slot 0's credit window to %d (max %d)"
        % (h.ns["_exec_credits"][0], window))


def test_a_websocket_successor_does_not_inherit_its_predecessors_disconnect(h):
    """`spawn_ws` carries the same rule, and the same consequence: a held
    101 whose `websocket.accept` is swallowed as "already gone" is answered
    403 instead — a WebSocket that refuses itself."""
    h.job(0, "hold")
    h.settle()
    # One batch again: the disconnect and the upgrade job are read by a
    # single `_on_submit` callback, so `spawn_ws` runs while the previous
    # connection's disconnect is still pending on the slot -- the only
    # ordering in which the rule matters.
    h.disconnect(0)
    h.job(0, "ws")
    h.settle()
    kinds = h.kinds(0)
    assert "ws_accept" in kinds, (
        "the WebSocket's accept never reached the loop — the slot's stale "
        "disconnect swallowed it: %r" % (kinds,))
    assert "ws_reject" not in kinds, (
        "the handshake was rejected: %r" % (kinds,))


def test_a_successors_receive_does_not_hear_its_predecessors_disconnect(h):
    """`spawn` drops the slot's disconnect future before its task exists.

    A receive() parked before the response is over waits on a future kept
    by SLOT, which the loop's disconnect tag resolves. The tag precedes the
    next connection's job on the channel, so when the slot is recycled in
    one batch the previous task has not finished yet, and when it does it
    no longer owns the slot: its cleanup does not run, and the resolved
    future stays on the slot. Without the drop, the successor's receive()
    found it and returned `http.disconnect` at once, with its client still
    connected. Under Starlette's StreamingResponse that listener ends the
    stream, so the next client's stream ended as it began.

    Both requests are streams, because a stream is what the loop tags. A
    socket never waits on this future, so `spawn_ws` dropping it has no
    test: no socket's receive() can tell. A socket hears its client leave
    through an inbox, which the next test holds to the socket's task."""
    h.job(0, "listen")
    h.settle()
    assert h.kinds(0)[:1] == ["stream_start"], (
        "the first stream did not start: %r" % (h.kinds(0),))
    first = h.ns["_exec_slot_task"][0]
    assert 0 in h.ns["_exec_disconnects"], (
        "the first stream is not parked in receive() on the slot's future, "
        "so the rule is not reached: %r" % (h.kinds(0),))
    mark = len(h.events)
    # One batch: the disconnect for the old connection and the job for the
    # new one, read by a single `_on_submit` callback, in FIFO order.
    h.disconnect(0)
    h.job(0, "listen")
    h.settle()
    heard = [msg for task, msg in h.heard if task is not first]
    assert not heard, (
        "the successor's receive() returned %r before its client left: it "
        "heard the disconnect that closed the connection before it" % (heard,))
    after = [e[0] for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert "stream_start" in after, "the successor never started: %r" % after
    assert "stream_end" not in after and "stream_abort" not in after, (
        "the successor's stream was ended before its client left: %r"
        % (after,))
    second = h.ns["_exec_slot_task"].get(0)
    assert second is not None and second is not first \
        and not second.done(), "the successor is not still streaming"
    # And its own client's departure does reach it.
    h.disconnect(0)
    h.settle()
    assert second.done(), "the successor outlived its own disconnect"


def test_a_websocket_successors_receive_does_not_hear_its_predecessors_disconnect(h):
    """A socket's inbox is its own task's, made by `_serve_one_ws`.

    The WebSocket twin of the test above. `_exec_on_disconnect` queues a
    socket's disconnect, with its client's close code, into the inbox its
    receive() reads. A socket that is not in receive() when its client
    leaves (one that only pushes, or is between receives) leaves that
    disconnect unread, and when the loop recycles the slot in one batch,
    the next socket starts before the old one has finished. Kept by slot,
    the inbox passed to the next socket, whose first receive() returned
    the old client's disconnect, close code 1001 and all, with its own
    client still connected. An application that ends at its disconnect,
    as this one does, ended there."""
    h.job(0, "wshold")
    h.settle()
    assert "ws_accept" in h.kinds(0), (
        "the first socket was not accepted: %r" % (h.kinds(0),))
    # One batch: the first socket's client leaves with 1001 while the socket
    # waits outside receive(), and the next handshake lands on the slot.
    h.disconnect(0, 1001)
    h.job(0, "wslog")
    h.settle()
    assert h.kinds(0).count("ws_accept") == 2, (
        "the next socket was not accepted: %r" % (h.kinds(0),))
    assert h.ws_log == [], (
        "the next socket's receive() returned %r before its client left: "
        "its predecessor's disconnect" % (h.ws_log,))
    # And it is listening, on the inbox the loop now feeds for the slot.
    h.ws_message(0, "hello")
    h.settle()
    assert h.ws_log == [("msg", "hello")], (
        "the next socket did not receive its own client's message: %r"
        % (h.ws_log,))


def test_a_websocket_recycle_forgets_the_predecessors_accept(h):
    """`_exec_ws_accepted` names a SLOT; the accept belongs to a task.

    An accepted socket's task is still winding down when the loop recycles
    its slot into a new handshake, and ownership (correctly) keeps its late
    done-callback from wiping the successor's state -- so without the
    spawn-side clear the successor inherits the accept. It then looks
    pre-accepted: an app that returns without answering its handshake sends
    ws_close instead of ws_reject, the held 101 is never released, and the
    client hangs against a clean server log."""
    h.job(0, "wshold")
    h.settle()
    assert "ws_accept" in h.kinds(0), (
        "the first socket was never accepted: %r" % (h.kinds(0),))
    mark = len(h.events)
    # One batch again: the disconnect and the new handshake's job are read
    # by a single `_on_submit` callback, so `spawn_ws` runs while the
    # previous task is still alive and its accept is still on the slot.
    h.disconnect(0)
    h.job(0, "wsnoanswer")
    h.settle()
    after = [e[0] for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert "ws_reject" in after, (
        "the unanswered handshake was not rejected -- the successor "
        "inherited the previous socket's accept: %r" % (after,))
    assert "ws_close" not in after, (
        "the successor closed a socket it never accepted: %r" % (after,))


def test_a_stream_sent_from_a_child_task_marks_the_owner(h):
    """Starlette (FastAPI, FastHTML) produces a StreamingResponse's body
    inside an anyio task group, so `send` arrives from a CHILD task. The
    streaming mark and the cancellable stream task belong to the slot's
    OWNER regardless: marked on the child, the owner's done-callback took
    the stream for a buffered result and raised `TypeError` unpacking
    None -- one traceback per streamed response, in production logs --
    and a disconnect cancelled a task the app's group would restart
    around rather than the request."""
    caught = []
    h.loop.set_exception_handler(lambda loop, ctx: caught.append(ctx))
    # The FastAPI shape: a stream that finishes on its own.
    h.job(0, "childfinish")
    h.settle()
    assert "stream_end" in h.kinds(0), (
        "the child-produced stream did not end: %r" % (h.kinds(0),))
    assert not caught, (
        "a done-callback raised after a finished child-produced stream: %r"
        % (caught[0].get("exception"),))
    # The disconnect shape: the owner must be the task that is marked,
    # recorded for cancellation, and cancelled.
    h.job(1, "childhold")
    h.settle()
    assert h.kinds(1)[:1] == ["stream_start"], (
        "the held child-produced stream did not start: %r" % (h.kinds(1),))
    owner = h.ns["_exec_slot_task"].get(1)
    assert owner is not None, "slot 1 has no owning task"
    assert getattr(owner, "_m0_streaming", False), (
        "the streaming mark landed on the child task, not the owner")
    assert h.ns["_exec_stream_tasks"].get(1) is owner, (
        "the stream task recorded for cancellation is not the owner")
    h.disconnect(1)
    h.settle()
    assert owner.done(), "the owner was not cancelled by the disconnect"
    assert 1 not in h.ns["_exec_slot_task"], (
        "the disconnected owner did not release its slot")
    assert not caught, (
        "a done-callback raised after a disconnected child-produced "
        "stream: %r" % (caught[0].get("exception"),))


def test_an_eager_stream_sent_from_a_child_task_marks_the_owner(h):
    """B29, the child's shape: the rule above under an eager task factory.

    Starlette's StreamingResponse sends its body from a child task. Under
    an eager task factory that child's first step runs inside the request
    task's first step, which runs inside `spawn`'s `create_task`, before
    `spawn` records any owner for the slot, so the switch fell back to
    `asyncio.current_task()`: the child. Marked there, a client's
    departure cancelled the child, the owner ended with it, and its
    done-callback, finding no stream on it, reported an error for the
    slot after the stream's head."""
    h.loop.set_task_factory(asyncio.eager_task_factory)
    h.job(1, "childhold")
    h.settle()
    assert h.kinds(1)[:1] == ["stream_start"], (
        "the held child-produced stream did not start: %r" % (h.kinds(1),))
    owner = h.ns["_exec_slot_task"].get(1)
    assert owner is not None, "slot 1 has no owning task"
    head = len(h.events)
    marked = getattr(owner, "_m0_streaming", False)
    recorded = h.ns["_exec_stream_tasks"].get(1)
    assert marked and recorded is owner, (
        "in an eager first step the streaming mark %s on the owner, and the "
        "stream task is %s" % (
            "is" if marked else "is not",
            "the owner" if recorded is owner else "none" if recorded is None
            else "the child that sent the body"))
    h.disconnect(1)
    h.settle()
    late = [e[0] for e in h.events[head:]
            if len(e) > 1 and e[1] == 1 and e[0] in ("err", "done")]
    assert not late, (
        "the slot was answered after its stream's head: %r" % (late,))
    assert owner.done(), "the owner outlived its client's disconnect"


def test_a_websocket_send_waits_for_its_window(h):
    """`websocket.send` is credit-gated, so a flooding app waits.

    Ungated it filled the loop's per-slot outbox, and every frame past
    `MAX_PENDING_BYTES` was refused -- a message stream with holes the peer
    has no protocol-level way to detect. The loop already acked a socket's
    drained bytes; the window they are credited to is seeded at
    `websocket.accept`.

    Credit is charged in ENCODED frame bytes, which is what the loop acks,
    so the count here is exact rather than approximate."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    frame = h.ns["_ws_frame_bytes"](Harness.WS_FLOOD_SIZE)
    fits = window // frame
    h.job(0, "wsflood")
    h.settle()
    sends = h.kinds(0).count("ws_send")
    assert sends == fits, (
        "%d frames left the app with no acks; one window of %d bytes holds "
        "%d frames of %d. The send is not waiting for credit."
        % (sends, window, fits, frame)
    )
    assert "ws_close" not in h.kinds(0), (
        "the app reached its close while still blocked on the window")
    # Drain-acks for eight frames: exactly eight more must go out.
    h.ack(0, frame * 8)
    h.settle()
    assert h.kinds(0).count("ws_send") == fits + 8, (
        "credit for 8 frames released %d, not 8: %r"
        % (h.kinds(0).count("ws_send") - fits, h.kinds(0)))
    # And the window never exceeds itself, whatever arrives.
    assert h.ns["_exec_credits"][0] <= window


def test_a_gone_sockets_hook_can_send_to_the_others(h):
    """A send is judged by the connection it ADDRESSES, not by the task
    making it. A chat room's disconnect hook runs on the task whose client
    has gone and sends to the sockets still here. Judged by the caller, every
    one of those sends was refused silently: "someone left" reached 0 of 3
    clients where uvicorn delivered 3 of 3."""
    h.job(0, "wschat")
    h.job(1, "wschat")
    h.settle()
    assert "ws_accept" in h.kinds(0) and "ws_accept" in h.kinds(1), (
        "both sockets were not accepted: %r / %r" % (h.kinds(0), h.kinds(1)))
    mark = len(h.events)
    h.disconnect(0)
    h.settle()
    told = [e[3] for e in h.events[mark:] if e[0] == "ws_send" and e[1] == 1]
    assert told == [b"left:0"], (
        "the socket still connected was not told who left: %r" % (told,))


def test_a_stale_socket_send_never_reaches_the_slots_next_client(h):
    """The security half. The loop recycles a slot the instant it closes a
    connection, so a send kept by the application for a client that has
    gone, called from any live task, addressed the NEXT client on that
    slot. Measured on FastAPI's documented chat example: the new client
    received every message meant for the one that left. It must raise, as
    uvicorn's `ClientDisconnected` does, and emit nothing."""
    h.job(0, "wskeep")
    h.settle()
    stale = h.ws_sends[0]
    # One batch: the old client's disconnect, and a new client's handshake
    # landing on the same slot.
    h.disconnect(0)
    h.job(0, "wskeep")
    h.settle()
    assert h.kinds(0).count("ws_accept") == 2, (
        "the second client was not accepted on the slot: %r" % (h.kinds(0),))
    mark = len(h.events)
    result = h.run(h.foreign(stale, {"type": "websocket.send",
                                     "text": "for the client who left"}))
    leaked = [e for e in h.events[mark:] if e[0] == "ws_send" and e[1] == 0]
    assert not leaked, (
        "a message for the client who left was sent to the slot's new "
        "client: %r" % (leaked,))
    assert result == "ClientDisconnected", (
        "a send to a gone socket must raise ClientDisconnected, got %r"
        % (result,))


def test_a_send_from_a_finished_socket_is_refused(h):
    """A socket whose application returned is over. Its task finished and
    released the slot BEFORE the loop's disconnect tag, so nothing stamped
    it; being finished is what makes it gone."""
    h.job(0, "wsquick")
    h.settle()
    stale = h.ws_sends[0]
    h.disconnect(0)
    h.job(0, "wskeep")
    h.settle()
    mark = len(h.events)
    result = h.run(h.foreign(stale, {"type": "websocket.send",
                                     "text": "late"}))
    leaked = [e for e in h.events[mark:] if e[0] == "ws_send" and e[1] == 0]
    assert not leaked, (
        "a finished socket's send reached the slot's new client: %r"
        % (leaked,))
    assert result == "ClientDisconnected", result


def test_a_stale_stream_send_never_reaches_the_slots_next_response(h):
    """The same leak on a streamed HTTP response: a push hub's stale
    `send` wrote "PRIVATE for xavier" into yara's stream. Under the spec
    version this server advertises (2.3) a send after a disconnect is a
    no-op, and uvicorn's is: it must return quietly and emit nothing."""
    h.job(0, "storehold")
    h.settle()
    stale = h.http_sends[0]
    h.disconnect(0)
    h.job(0, "hold")
    h.settle()
    assert h.kinds(0).count("stream_start") == 2, (
        "the second stream did not start on the slot: %r" % (h.kinds(0),))
    mark = len(h.events)
    result = h.run(h.foreign(stale, {"type": "http.response.body",
                                     "body": b"STALE", "more_body": True}))
    leaked = [e for e in h.events[mark:]
              if e[0] == "stream_chunk" and e[1] == 0 and b"STALE" in e[2]]
    assert not leaked, (
        "a gone stream's bytes were written into the slot's next response")
    assert result == "returned", (
        "a send to a gone stream must be a quiet no-op, got %r" % (result,))
    # (No whole-window check here: the successor is still holding its first
    # 1024 bytes in flight, unacked, which is what a live stream does.)


def test_a_socket_disconnect_reaches_the_app_through_receive(h):
    """uvicorn's contract, and the one FastAPI's documentation is written
    against: the disconnect is a `websocket.disconnect` from receive(), and
    the task is NOT cancelled. Cancelled, the `except WebSocketDisconnect:`
    cleanup never ran: the departed client stayed in the manager's list for
    ever and every later broadcast walked into it."""
    h.job(0, "wsexcept")
    h.settle()
    task = h.ns["_exec_slot_task"][0]
    h.disconnect(0)
    h.settle()
    assert h.cleanups == [1006], (
        "the app's own disconnect cleanup did not run: %r" % (h.cleanups,))
    assert not task.cancelled(), "the socket's task was cancelled"


def test_a_receive_after_the_disconnect_says_so_again(h):
    """Nothing will ever fill the queue again, so a second receive() must
    not wait on it. With the task no longer cancelled, that wait would hold
    it for ever."""
    h.job(0, "wsexcept")
    h.settle()
    h.disconnect(0)
    h.settle()
    assert h.second_receive == ["websocket.disconnect"], (
        "a receive() after the disconnect did not return it again: %r"
        % (h.second_receive,))


def test_the_drain_ends_a_socket_blocked_outside_receive(h):
    """A socket task is told through receive() and never cancelled for it,
    so one that never calls receive() is still running at shutdown. The
    drain gives every task the grace, then cancels the sockets still
    running. Without that, shutdown waits for them until the Mojo join's
    5 s bound, then `_exit`s."""
    h.ns["_WS_DRAIN_GRACE"] = 0.05
    h.job(0, "wsblocked")
    h.settle()
    task = h.ns["_exec_slot_task"][0]
    h.disconnect(0)
    h.settle()
    assert not task.done(), "the blocked socket's task was cancelled early"
    h.pill()
    assert h.run_until_stopped(timeout=3.0), (
        "the executor never stopped: the drain waited on a socket task "
        "blocked outside receive()")
    assert task.cancelled(), "the drain stopped without ending the socket"


def test_a_response_is_answered_at_its_final_body(h):
    """Starlette runs a response's background tasks after its final body,
    inside the same call, so answering when the application RETURNED held
    every such response for as long as its background work took: 1.5 s for
    a task that sleeps 1.5 s, where uvicorn answers at once."""
    h.job(0, "background")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][4] == b"answered", (
        "the response was not answered while its background work ran: %r"
        % (h.kinds(0),))
    first = h.ns["_exec_slot_task"][0]
    assert not first.done(), "the background work is not still running"
    # Keep-alive: the next request on the same connection is served while
    # the first request's background work runs...
    h.job(0, "plain")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert [d[4] for d in done] == [b"answered", b"plain"], (
        "the second request was not answered: %r" % (h.kinds(0),))
    # ...and the client leaving does not cancel that work.
    h.disconnect(0)
    h.settle()
    assert not first.cancelled(), "the disconnect cancelled background work"
    h.release.set()
    h.settle()
    assert h.bg_done, "the background work never finished"
    assert h.kinds(0).count("done") == 2 and "err" not in h.kinds(0), (
        "the late finish answered the slot again: %r" % (h.kinds(0),))


def test_a_stream_ends_at_its_final_body(h):
    """The streamed path had the same wait (its end frame was sent from
    `run`'s finally), and it is the path every response takes under
    Starlette's BaseHTTPMiddleware."""
    h.job(0, "streambg")
    h.settle()
    assert "stream_end" in h.kinds(0), (
        "the stream did not end while its background work ran: %r"
        % (h.kinds(0),))
    owner = h.ns["_exec_slot_task"][0]
    h.disconnect(0)
    h.settle()
    assert not owner.cancelled(), (
        "a disconnect after the stream ended cancelled its background work")
    h.release.set()
    h.settle()
    assert h.bg_done
    ends = [k for k in h.kinds(0) if k in ("stream_end", "stream_abort")]
    assert ends == ["stream_end"], ends


def test_an_error_after_the_final_body_keeps_the_apps_response(h):
    """ServerErrorMiddleware sends a finished 500 and THEN re-raises. The
    executor used to answer with its own "Failed to process request", so a
    FastHTML developer never saw `debug=True`'s traceback page."""
    h.job(0, "failafter")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][2] == 500 \
        and done[0][4] == b"app error page", (
            "the application's own 500 was not what answered: %r" % (done,))
    assert "err" not in h.kinds(0), "the slot was answered twice"
    logs = [e[2] for e in h.events if e[0] == "log" and e[1] == 0]
    assert logs and "kaboom after body" in logs[0], (
        "the late error never reached the log: %r" % (logs,))


def test_an_error_before_the_response_is_logged_with_its_traceback(h):
    """The log line was `request raised: KeyError: 'kaboom before'`. The
    file and line an application author needs were nowhere, where uvicorn
    logs the traceback."""
    h.job(0, "failbefore")
    h.settle()
    errs = [e[2] for e in h.events if e[0] == "err" and e[1] == 0]
    assert errs, "no error was reported: %r" % (h.kinds(0),)
    assert errs[0].splitlines()[0] == "KeyError: 'kaboom before'", errs[0]
    assert "Traceback (most recent call last)" in errs[0], (
        "the error was reported without its traceback: %r" % (errs[0],))


def test_a_late_error_is_logged_with_its_traceback(h):
    h.job(0, "failafter")
    h.settle()
    logs = [e[2] for e in h.events if e[0] == "log" and e[1] == 0]
    assert logs and "Traceback (most recent call last)" in logs[0], logs


def test_a_socket_whose_app_raises_closes_with_1011(h):
    """RFC 6455 7.4.1: 1011 is "an unexpected condition". 1000 told the
    client that all went well."""
    h.job(0, "wsboom")
    h.settle()
    codes = [e[2] for e in h.events if e[0] == "ws_close" and e[1] == 0]
    assert codes == [1011], "a raising app's socket closed with %r" % codes
    notes = [e[2] for e in h.events if e[0] == "stream_note" and e[1] == 0]
    assert notes and "ws kaboom" in notes[0] \
        and "Traceback (most recent call last)" in notes[0], notes


def test_a_disconnect_that_escapes_the_app_is_not_an_error(h):
    """The client left and the app let ClientDisconnected escape: the
    connection is over, which uvicorn does not log either. Nothing is
    sent to it once the shim has read the disconnect.

    Judged from the READ, not from the moment the tag is written. The app
    ticks every 5 ms, and a tick whose timer fires in the last pass of the
    first settle() leaves its task step queued when that run stops; the
    next run takes it before the disconnect's reader, so the socket is
    sent one tick the shim could not yet know was unwanted. Judged from
    the write, that was a failure in 2 of 300 local runs and on one macOS
    CI run. `dispatch` records each event as the shim emits it, so the
    index taken where `_exec_on_disconnect` runs splits the events at the
    read exactly."""
    read_at = []
    on_disconnect = h.ns["_exec_on_disconnect"]

    def recording(slot, code=0):
        if slot == 0 and not read_at:
            read_at.append(len(h.events))
        return on_disconnect(slot, code)

    # The submit reader calls it by its global name, looked up per call.
    h.ns["_exec_on_disconnect"] = recording
    h.job(0, "wsescape")
    h.settle()
    h.disconnect(0)
    h.settle(passes=120)
    assert read_at, "the shim never read the disconnect"
    after = [e[0] for e in h.events[read_at[0]:] if len(e) > 1 and e[1] == 0]
    assert "stream_note" not in after, (
        "a client's departure was logged as an application error: %r"
        % (after,))
    assert "ws_close" not in after and "ws_send" not in after, after


# --- the whole-branch review's findings (2026-09-23) -----------------------
#
# Each of these reproduces a finding the review made against the first cut
# of L20-L24: C1 a socket that ends with NO disconnect tag (the loop tags only
# what is still subscribed, and an app's own close unsubscribes first), C2 a
# leftover task answering the slot's next request, I1 receive() after the
# response, I2 credit charged to a socket that has gone, I3 rules the suite
# did not pin, M4 the eager task factory. `Harness.disconnect()` always tags,
# which is how the first cut passed: these recycle the slot WITHOUT one.


def test_a_socket_the_app_closed_refuses_its_kept_send(h):
    """C1: nothing stamps a socket the APPLICATION closed -- the loop sees
    no subscription left when the connection ends -- so the socket's own
    record of its close is what must refuse a kept send once the slot has
    a new client. Modelled with no disconnect tag at all."""
    h.job(0, "wsclosehold")
    h.settle()
    assert "ws_close" in h.kinds(0), h.kinds(0)
    stale = h.ws_sends[0]
    h.job(0, "wskeep")          # the next client, with no tag in between
    h.settle()
    mark = len(h.events)
    result = h.run(h.foreign(stale, {"type": "websocket.send",
                                     "text": "for the first client"}))
    leaked = [e for e in h.events[mark:] if e[0] == "ws_send" and e[1] == 0]
    assert not leaked, (
        "a socket the app closed sent into the slot's next client: %r"
        % (leaked,))
    assert result != "returned", (
        "a send after the app's own close returned as if it went out")


def test_a_socket_the_app_closed_does_not_close_the_next_client(h):
    """C1: a socket whose app closed it and returned later ran its finally
    against the SLOT's accept -- the next client's -- and closed that
    client (measured live: the next client closed at +1.00 s)."""
    h.job(0, "wsclosewait")
    h.settle(passes=5)
    assert "ws_close" in h.kinds(0), h.kinds(0)
    h.job(0, "wskeep")
    h.settle(passes=120)
    kinds = h.kinds(0)
    assert kinds.count("ws_close") == 1 and "ws_reject" not in kinds, (
        "a closed socket's finally reached the slot's next client: %r"
        % (kinds,))


def test_a_second_close_is_not_a_rejection(h):
    """C1: a second close from an app used to fall through to `ws_reject`,
    which the loop answers by refusing whatever handshake holds the slot
    next with a 403."""
    h.job(0, "wsclosetwice")
    h.settle()
    kinds = h.kinds(0)
    assert kinds.count("ws_close") == 1 and "ws_reject" not in kinds, kinds


def test_a_receive_after_the_apps_own_close_is_a_disconnect(h):
    """C1: after its own close an app waits for the client's reply, which
    uvicorn delivers as websocket.disconnect. Nothing told the executor, so
    the wait was for ever: a Channels consumer that closes itself stayed in
    its groups for good."""
    h.job(0, "wscloserecv")
    h.settle()
    assert h.second_receive == ["websocket.disconnect"], (
        "a receive() after the app's own close did not end: %r"
        % (h.second_receive,))


def test_a_leftover_task_never_answers_the_slots_next_request(h):
    """C2: answering at the final body made `send` a completion site of its
    own, and it did not know the done-callback had already answered the
    job. A task the application left behind answered the SLOT'S NEXT
    request with its response -- another client's, live."""
    h.job(0, "leftover")
    h.settle(passes=5)
    h.job(0, "plain")
    h.settle(passes=80)
    answers = [e for e in h.events if e[0] in ("done", "err") and e[1] == 0]
    assert not [e for e in answers if e[0] == "done" and e[4] == b"LATE"], (
        "a leftover task's late answer reached the slot: %r" % (answers,))
    assert [e[0] for e in answers] == ["err", "done"], answers


def test_receive_after_the_response_is_a_disconnect(h):
    """I1: uvicorn answers a receive() after the response with
    http.disconnect at once. A buffered response gets no disconnect tag,
    so the wait was for the life of the process -- and held the shutdown
    drain to the join bound."""
    h.job(0, "bgreceive")
    h.settle()
    assert h.bg_receive == ["http.disconnect"], (
        "a receive() after the response did not answer: %r" % (h.bg_receive,))


def _fill_channel(h, slot):
    """Stop the loop and fill the channel, from two streams at `slot` and
    the one after: what is left has room for no 16 KB piece."""
    h.stall()
    for s in range(slot, slot + 2):
        h.job(s, "bytes%d" % h.ns["_ASGI_CREDIT_WINDOW"])
    h.settle()
    left = h.ns["_ASGI_CHANNEL_WINDOW"] - h.unread
    assert 0 <= left < 16384, "the channel has room for %d bytes" % left


def test_a_gone_socket_is_not_charged_for_the_room_it_woke_to(h):
    """I2: a send that waited for room, and whose socket went while it did,
    charged the slot's window when the room came. The slot is the next
    client's by then, and so was the window."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    h.job(0, "wskeep")
    h.settle()
    _fill_channel(h, 1)
    pusher = h.loop.create_task(h.foreign(
        h.ws_sends[0], {"type": "websocket.send", "bytes": b"z" * 16384}))
    h.settle()
    assert not pusher.done(), "the send never had to wait for room"
    h.disconnect(0)
    h.job(0, "wshold")
    h.read()
    h.settle()
    assert pusher.done() and pusher.result() == "ClientDisconnected", (
        "a send whose socket had gone did not say so: %r" % (pusher,))
    assert h.ns["_exec_credits"][0] == window, (
        "%d bytes of the next client's window were charged to a socket that "
        "had gone" % (window - h.ns["_exec_credits"][0]))


def test_a_gone_stream_is_not_charged_for_the_room_it_woke_to(h):
    """I2, the stream half: a hub pushing to a held stream waits in a task
    that is not the stream's, so nothing cancels it when the client goes."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    h.job(0, "storehold")
    h.settle()
    _fill_channel(h, 1)
    pusher = h.loop.create_task(h.foreign(
        h.http_sends[0], {"type": "http.response.body", "body": b"z" * 16384,
                          "more_body": True}))
    h.settle()
    assert not pusher.done(), "the push never had to wait for room"
    mark = len(h.events)
    h.disconnect(0)
    h.job(0, "wshold")
    h.read()
    h.settle()
    assert pusher.done() and pusher.result() == "returned", (
        "a push to a gone stream was not a quiet no-op: %r" % (pusher,))
    assert h.ns["_exec_credits"][0] == window, (
        "%d bytes of the next client's window were charged to a stream that "
        "had gone" % (window - h.ns["_exec_credits"][0]))
    sent = [e[0] for e in h.events[mark:]
            if len(e) > 1 and e[1] == 0 and e[0] == "stream_chunk"]
    assert not sent, "the push reached the slot's next client"


def test_streams_nobody_reads_hold_up_no_other(h):
    """SPEC L45. What bounds every stream together is the room in the chunk
    channel, and bytes parked for a client that is not reading are not in
    it. Counted until the CLIENT took them, two unread streams held all of
    it: every other stream and socket in the process was sent nothing, for
    as long as the two stayed connected."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    for slot in range(8):
        h.job(slot, "wsflood" if slot % 2 else "bytes%d" % (4 * window))
    h.settle()
    frame = h.ns["_ws_frame_bytes"](Harness.WS_FLOOD_SIZE)
    for slot in range(8):
        sent = sum(len(e[-1]) for e in h.events if len(e) > 1
                   and e[1] == slot and e[0] in ("stream_chunk", "ws_send"))
        fits = window // frame * Harness.WS_FLOOD_SIZE if slot % 2 else window
        assert sent == fits, (
            "with no client reading, slot %d was sent %d bytes and its own "
            "window is %d" % (slot, sent, fits))
    h.job(8, "finish")
    h.job(9, "wskeep")
    h.settle()
    assert "stream_end" in h.kinds(8), (
        "a stream beside eight unread ones never ended: %r" % (h.kinds(8),))
    said = h.run(h.foreign(h.ws_sends[-1],
                           {"type": "websocket.send", "text": "hello"}))
    assert said == "returned" and "ws_send" in h.kinds(9), (
        "a socket beside eight unread streams could not send: %r" % said)


def test_the_channel_holds_what_fits_and_no_more(h):
    """The chunk channel is one socket pair with a finite buffer, and a send
    past it waits with the thread, every other request on the loop behind
    it. Twelve streams at once were enough (the soak record, 2026-08-26)."""
    limit = h.ns["_ASGI_CHANNEL_WINDOW"]
    h.stall()
    for slot in range(12):
        h.job(slot, "wsflood" if slot % 2 else "bytes65536")
    h.settle()
    assert 0 < h.unread <= limit, (
        "%d bytes in a channel nobody is reading; the limit is %d"
        % (h.unread, limit))


def test_room_in_the_channel_is_noticed_without_an_ack(h):
    """The loop's acks say it has been through the channel, and it acks what
    a client took. When all it read was for clients that are not reading
    there is none, so the wait ends on a timer too: without it, a stream
    that met a full channel waited for some other client to read."""
    _fill_channel(h, 0)
    h.job(3, "bytes32768")
    h.settle(passes=5)
    assert "stream_chunk" not in h.kinds(3), "the channel was not full"
    h.read()
    h.settle(passes=20)
    assert "stream_chunk" in h.kinds(3), (
        "the loop read the channel and the stream waiting for it was not "
        "told")


def test_an_ack_ends_the_wait_for_the_channel_at_once(h):
    """The timer is for when no ack comes. A stream waiting for the channel
    beside clients that read is woken by the ack, in the pass that made the
    room."""
    h.ns["_ROOM_RETRY"] = 60
    _fill_channel(h, 0)
    h.job(3, "bytes32768")
    h.settle(passes=5)
    assert "stream_chunk" not in h.kinds(3), "the channel was not full"
    h.read()
    h.ack(0, 32768)
    h.settle(passes=20)
    assert "stream_chunk" in h.kinds(3), (
        "an ack for another stream did not wake the one waiting for the "
        "channel")


def test_one_turn_sends_so_much_and_no_more(h):
    """A send with room does not suspend its task, so bodies yielded with no
    await of their own went out whole, one after the other in one turn of
    the asyncio loop, and a request that had arrived behind sixteen of them
    waited for all sixteen: 14.9 ms where the old limit on bytes in flight
    had kept it to 2.3. Eight arrive with a plain request behind them, in one
    read: it is answered once a turn's worth has gone, and they all end."""
    for slot in range(8):
        h.job(slot, "tiny")
    h.job(8, "plain")
    h.settle()
    turn = h.ns["_ASGI_TURN"] // (100 + h.ns["_ASGI_SEND_COST"]) + 2
    kinds = [(e[0], e[1]) for e in h.events if len(e) > 1]
    ahead = [k for k, _ in kinds[:kinds.index(("done", 8))]].count("stream_chunk")
    assert 0 < ahead <= turn, (
        "%d pieces went out ahead of a request that arrived with them; a "
        "turn is %d" % (ahead, turn))
    for slot in range(8):
        assert h.kinds(slot).count("stream_chunk") == Harness.TINY_PIECES
        assert h.kinds(slot)[-1] == "stream_end", h.kinds(slot)[-1]


def _counting_waits(h):
    """How often each send waited for a turn, and how many turns ended."""
    waits, ended = [], []
    spend, wait, over = (h.ns[n] for n in ("_spend", "_next_turn", "_turn_over"))

    async def counted_spend(slot, owner, nbytes):
        me = asyncio.current_task()
        me.waits = 0
        try:
            return await spend(slot, owner, nbytes)
        finally:
            waits.append(me.waits)

    async def counted_wait(room):
        asyncio.current_task().waits += 1
        await wait(room)

    h.ns["_spend"], h.ns["_next_turn"] = counted_spend, counted_wait
    h.ns["_turn_over"] = lambda: (ended.append(1), over())
    return waits, ended


def test_a_turn_wakes_no_more_than_can_use_it(h):
    """Woken all together at the end of every turn, all but the first few
    streams found the next one spent and waited again. Sixty-four of them
    spent a third of their rate on it. Of the sixteen here about three wait
    for each turn; woken all together, nine did."""
    waits, ended = _counting_waits(h)
    for slot in range(16):
        h.job(slot, "tiny")
    h.settle(passes=400)
    assert all(h.kinds(slot)[-1] == "stream_end" for slot in range(16))
    assert len(ended) > 16 and sum(waits) <= 5 * len(ended), (
        "%d waits for %d turns" % (sum(waits), len(ended)))


def test_a_send_waits_for_one_turn_at_most(h):
    """The turn it waited for may be spent when it comes to run, by requests
    that arrived meanwhile. Made to wait again it goes to the back of the
    line, and under a steady arrival of those it is never served."""
    waits, _ = _counting_waits(h)
    for slot in range(4):
        h.job(slot, "tiny")
    for n in range(20):
        for slot in range(10 + 3 * n, 13 + 3 * n):
            h.job(slot, "bytes65536")
        h.settle(passes=1)
    h.settle(passes=400)
    assert max(waits) == 1, "a send waited for %d turns" % max(waits)


def test_a_wait_that_was_cancelled_does_not_end_the_turns(h):
    """A client that leaves can have its stream's task cancelled in the line.
    Passing the turn to it raised out of the callback that ends turns, and
    everyone behind it waited for good."""
    for slot in range(8):
        h.job(slot, "tiny")
    waiting = h.ns["_turn_waiters"]
    for _ in range(50):
        h.settle(passes=1)
        if len(waiting) > 4:
            break
    assert len(waiting) > 4, "no line formed"
    gone = [s for s in range(8) if h.ns["_exec_slot_task"][s]._fut_waiter
            is waiting[0][0]]
    assert len(gone) == 1, "whose turn is next is not known"
    h.ns["_exec_slot_task"][gone[0]].cancel()
    h.settle(passes=400)
    for slot in set(range(8)) - set(gone):
        assert h.kinds(slot)[-1] == "stream_end", (
            "stream %d never ended after another was cancelled" % slot)


def test_a_stream_alone_on_its_loop_gives_way_to_nobody(h):
    """To give way is to let go of the GIL, and that cost a lone 50 KB body
    in 1,000 byte pieces a fifth of its rate. What it may send ahead of a
    request that arrives is its own window, as ever."""
    waits, ended = _counting_waits(h)
    h.job(0, "tiny")
    h.settle()
    assert h.kinds(0)[-1] == "stream_end", h.kinds(0)[-1]
    assert len(waits) == Harness.TINY_PIECES and not ended, (
        "it gave way %d times in %d sends" % (sum(waits), len(waits)))


def test_an_ack_begins_a_turn(h):
    """A stream that waits for its client at every window has given up its
    turn already. Counted on across those waits, its sends came to a turn's
    worth every other window, and it gave up one more for nobody, here
    beside a socket that says nothing: a lone download of 64 KB pieces ran
    at 0.90 of its speed."""
    h.job(1, "wskeep")
    h.settle()
    window, ended = h.ns["_ASGI_CREDIT_WINDOW"], []
    over = h.ns["_turn_over"]
    h.ns["_turn_over"] = lambda: (ended.append(1), over())
    h.job(0, "bytes%d" % (8 * window))
    h.settle(passes=5)
    for _ in range(7):
        h.ack(0, window)
        h.settle(passes=5)
    sent = sum(len(e[-1]) for e in h.events if e[0] == "stream_chunk")
    assert sent == 8 * window, "%d bytes of %d went" % (sent, 8 * window)
    assert not ended, (
        "a stream nobody waited behind was made to give up %d turns"
        % len(ended))


def test_two_sends_are_not_charged_for_the_same_room(h):
    """Two tasks sending to one socket, as every handler of a chat room
    does, both found credit, waited for the channel together, and were each
    charged for the same room. The loop's outbox holds one window, refuses
    the frame past it and ends the socket."""
    window = h.ns["_ASGI_CREDIT_WINDOW"]
    h.job(0, "wskeep")
    h.settle()
    _fill_channel(h, 1)
    sends = [h.loop.create_task(h.foreign(
        h.ws_sends[0], {"type": "websocket.send", "bytes": b"z" * 40000}))
        for _ in range(2)]
    h.settle()
    assert not any(t.done() for t in sends), "the sends never had to wait"
    h.read()
    h.settle()
    left = h.ns["_exec_credits"][0]
    assert left >= 0 and h.kinds(0).count("ws_send") == 1, (
        "two 40,000 byte messages went out on a window of %d, leaving %d"
        % (window, left))
    h.ack(0, 40004)
    h.settle()
    assert h.kinds(0).count("ws_send") == 2, "the second never followed"


def test_a_stale_stream_send_is_a_no_op_after_the_next_owner_cleans_the_slot(h):
    """`_spend` asks whether its stream has gone BEFORE it reads the slot.

    Two checks drop a send to a gone stream, and this is the case only
    this one covers. `send`'s asks whether the stream's task has FINISHED,
    and one whose finally is still awaiting cleanup has not. Reading the
    slot first fails once its next request has been answered and that
    request's task, the owner by then, has cleaned it. Unchecked, a hub's
    push to a stream whose client had gone raised `KeyError: 0` into the
    hub, where ASGI 2.3, and uvicorn, make it a quiet no-op; sent from the
    stream's own finally, the same KeyError was logged as an application
    error."""
    h.job(0, "slowclean")
    h.settle()
    stale = h.http_sends[0]
    first = h.ns["_exec_slot_task"][0]
    # One batch: the client leaves, and the next connection's request lands
    # on the recycled slot, is answered, and its task cleans the slot.
    h.disconnect(0)
    h.job(0, "plain")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert [d[4] for d in done] == [b"plain"], (
        "the next request was not answered: %r" % (h.kinds(0),))
    assert not first.done(), (
        "the first stream's cleanup is not still running, so the rule is "
        "not reached")
    assert 0 not in h.ns["_exec_credit_evts"], (
        "the next request's task did not clean the slot, so the rule is not "
        "reached")
    mark = len(h.events)
    result = h.run(h.foreign(stale, {"type": "http.response.body",
                                     "body": b"STALE", "more_body": True}))
    assert result == "returned", (
        "a send to a gone stream must be a quiet no-op once the slot's next "
        "owner has cleaned it, got %r" % (result,))
    after = [e for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert not after, "a gone stream's send reached the slot: %r" % (after,)
    h.release.set()
    h.settle()
    assert first.done(), "the first stream's cleanup never finished"


def test_a_finished_background_task_leaves_the_next_stream_alone(h):
    """I3: the completed branch of `_Cycle.done` cleans only as the slot's
    owner. Unowned, a keep-alive request's late finish pulled the NEXT
    request's credit window out from under its stream (KeyError: 0)."""
    h.job(0, "background")
    h.settle()
    h.job(0, "slow")
    h.settle(passes=2)
    h.release.set()
    h.settle()
    kinds = h.kinds(0)
    assert "stream_end" in kinds, kinds
    for bad in ("stream_note", "stream_abort", "err"):
        assert bad not in kinds, (
            "the first request's late finish broke the next one's stream: %r"
            % (kinds,))


def test_a_gone_streams_final_body_does_not_end_the_next_stream(h):
    """I3: a final body from a task whose client has gone -- here from a
    finally, after the disconnect cancelled it -- must not send an end
    frame: the slot may already be the next response's."""
    h.job(0, "finallyend")
    h.settle()
    mark = len(h.events)
    h.disconnect(0)
    h.job(0, "hold")
    h.settle()
    after = [e[0] for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert "stream_start" in after, after
    assert "stream_end" not in after, (
        "a gone stream's final body ended the slot's next stream: %r"
        % (after,))


def test_a_head_is_answered_at_its_first_streamed_body_and_never_streams(h):
    """L27: a HEAD's response is its head (RFC 9110 §9.3.2). A streaming
    application answers one as it answers a GET -- Starlette's
    StreamingResponse does -- and the executor switched it to streaming like
    any GET. The loop will not chunk a HEAD, so the body went to the wire
    raw after the head, 10,000 of 10,000 bytes measured, where a keep-alive
    connection's next response begins. It is answered at its first streamed
    body instead, with no body; the rest is dropped, and receive() then
    says the client has gone, which is what stops a StreamingResponse."""
    h.job(0, "headstream")
    h.settle()
    kinds = h.kinds(0)
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][2] == 200 and done[0][4] == b"", (
        "a HEAD was not answered once, with its head and no body: %r"
        % (kinds,))
    assert done[0][3] == [(b"content-type", b"text/plain")], done[0][3]
    assert not [k for k in kinds if k.startswith("stream")], (
        "a HEAD streamed: %r" % (kinds,))
    assert h.head_receive == ["http.disconnect"], h.head_receive
    assert h.head_finished, "the application's later sends did not return"


def test_a_bodiless_status_is_answered_at_its_first_streamed_body(h):
    """A 1xx, 204 or 304 has no content at all (RFC 9110 §6.4.1), and the
    loop frames none of them, so one streamed went to the wire raw exactly
    as a HEAD's body did. The WSGI side has never streamed one
    (`_stream_this`); the executor answers it at its first streamed body
    too."""
    h.job(0, "stream204")
    h.settle()
    kinds = h.kinds(0)
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][2] == 204 and done[0][4] == b"", (
        "a streamed 204 was not answered once, with no body: %r" % (kinds,))
    assert not [k for k in kinds if k.startswith("stream")], (
        "a 204 streamed: %r" % (kinds,))
    assert h.head_finished, "the application's later sends did not return"


def test_a_head_tells_a_listening_application_its_response_is_over(h):
    """A HEAD answered at its first streamed body is over for the loop, which
    saw an answer, not a stream, and so never sends a disconnect for it. A
    receive() parked from before that body -- Starlette's
    listen_for_disconnect under ASGI 2.3, Django's listener -- is what stops
    an endless StreamingResponse, and nothing woke it: the application ran
    for the life of the process, one task per HEAD, and held the shutdown
    drain open. The early answer wakes it with http.disconnect."""
    h.job(0, "headlisten")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][4] == b"", h.kinds(0)
    assert h.head_receive == ["http.disconnect"], (
        "the parked receive() was never told the response is over: %r"
        % (h.head_receive,))
    assert h.head_finished and h.head_task.done(), (
        "the application is still running after its HEAD was answered")
    assert not h.head_task.cancelled(), (
        "the listening application was cancelled, not told: its background "
        "work would not run")


def test_a_head_stops_an_application_that_never_listens(h):
    """An application that never calls receive() cannot be told its HEAD
    was answered, and an endless body nobody reads ran for ever (asgi_bare's
    /stream-forever). Before the early answer, the client's close cancelled
    it as a stream; now it is cancelled once `_HEAD_GRACE` has passed."""
    h.ns["_HEAD_GRACE"] = 0.02
    h.job(0, "headforever")
    h.settle(passes=120)
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][4] == b"", h.kinds(0)
    assert h.head_task is not None and h.head_task.done(), (
        "an application that never listens is still producing its HEAD's body")


def test_a_body_after_the_final_body_answers_nothing(h):
    """I3: once a response is answered, a further body has nothing to
    answer."""
    h.job(0, "twice")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1 and done[0][4] == b"first", done


def test_a_tight_producer_into_a_gone_stream_still_yields(h):
    """I3: a send into a gone stream is a no-op that YIELDS. A producer that
    loops on send with no other await would otherwise spin the executor
    thread, and its own cancellation could never land."""
    h.job(0, "storehold")
    h.settle()
    stale = h.http_sends[0]
    h.disconnect(0)
    h.settle()
    ran = [0]

    async def canary():
        while True:
            ran[0] += 1
            await asyncio.sleep(0)

    async def tight():
        c = asyncio.get_running_loop().create_task(canary())
        await asyncio.sleep(0)
        start = ran[0]
        for _ in range(50):
            await stale({"type": "http.response.body", "body": b"x",
                         "more_body": True})
        seen = ran[0] - start
        c.cancel()
        return seen
    seen = h.run(tight())
    assert seen > 0, (
        "fifty sends into a gone stream never yielded: a producer that "
        "loops on send would spin the executor")


def test_a_gone_requests_receive_says_so_at_once(h):
    """I3: a receive() on a request whose client has gone says so at once
    -- and never waits on the slot's disconnect future, which belongs to
    the slot's next request by then."""
    h.job(0, "storehold")
    h.settle()
    stale_receive = h.http_receives[0]
    h.disconnect(0)
    h.job(0, "hold")
    h.settle()

    async def twice():
        await stale_receive()       # the request body, never taken
        msg = await asyncio.wait_for(stale_receive(), 0.2)
        return msg["type"]
    assert h.run(twice()) == "http.disconnect"


def test_a_client_disconnect_after_the_response_is_not_logged(h):
    """I3: the client's departure escaping the app after its response was
    answered is not an application error."""
    h.job(0, "bgclientdisc")
    h.settle()
    assert "log" not in h.kinds(0), h.kinds(0)


def test_an_eager_task_factory_still_ends_its_stream(h):
    """M4: under asyncio.eager_task_factory the task runs its first step
    inside create_task, before `spawn` could record it; every "am I gone"
    then asked about None, and a streamed response never ended."""
    h.loop.set_task_factory(asyncio.eager_task_factory)
    h.job(0, "finish")
    h.settle()
    kinds = h.kinds(0)
    assert "stream_end" in kinds, kinds
    assert "stream_note" not in kinds and "err" not in kinds, kinds


def test_a_body_before_its_start_leaves_no_stray_bytes(h):
    """PR 1 review M5: a body sent before its start raises, and nothing of
    it may survive into the response an application that caught the error
    then sends properly. The chunk used to be appended before the check,
    so the answer went out as b'strayok'."""
    h.job(0, "bodyfirst")
    h.settle()
    done = [e for e in h.events if e[0] == "done" and e[1] == 0]
    assert len(done) == 1, h.kinds(0)
    assert done[0][4] == b"ok", done[0][4]


def _linger_then(h, successor):
    """A stream on slot 0 lingers past its disconnect (one cancel, which it
    swallows); `successor` is spawned on the recycled slot and then its own
    connection leaves. Returns the cancels the lingering task saw."""
    h.job(0, "linger")
    h.settle()
    assert h.kinds(0)[:1] == ["stream_start"], h.kinds(0)
    h.disconnect(0)
    h.settle()
    assert h.linger_cancels == 1, h.linger_cancels
    h.job(0, successor)
    h.settle()
    h.disconnect(0)
    h.settle()
    return h.linger_cancels


def test_a_websocket_spawn_forgets_the_previous_connections_stream_task(h):
    """PR 1 review M3: a socket spawned on a slot whose previous stream task
    is still winding down must not cancel that task again when the socket's
    own client leaves. The slot's stream-task entry named the old task, and
    only its owner's cleanup removed it. The socket must still be open when
    its client leaves: one that returns at once cleans the slot first."""
    assert _linger_then(h, "wskeep") == 1, h.linger_cancels


def test_an_http_spawn_forgets_the_previous_connections_stream_task(h):
    """The HTTP twin of M3: a request parked in receive() on the recycled
    slot leaves, and the previous connection's stream task is not cancelled
    a second time."""
    assert _linger_then(h, "longpoll") == 1, h.linger_cancels


def test_the_drain_ends_an_http_task_that_never_ends(h):
    """PR 3 review: the post-pill gather bounded sockets only, so an HTTP
    task that never ends -- background work after its response -- held
    run_forever open until the thread join gave up, and lifespan shutdown
    never ran. Past the grace every task is cancelled; work that finishes
    inside it is left to finish."""
    h.ns["_WS_DRAIN_GRACE"] = 0.02
    h.ns["_HTTP_DRAIN_GRACE"] = 0.2
    h.job(0, "forever")
    h.job(1, "slowbg")
    h.settle()
    assert [e for e in h.events if e[0] == "done" and e[1] == 0], h.kinds(0)
    h.run(asyncio.wait_for(h.ns["_gather_in_flight"](), 2.0))
    assert h.forever_ended, "the endless task was not ended"
    assert h.slowbg_done, "work inside the grace was cut short"
    assert not h.ns["_exec_tasks"], h.ns["_exec_tasks"]


def test_an_error_is_described_once(h):
    """PR 1 review M6: the log's description led with the one-line summary
    and then the traceback, whose last line is the same summary."""
    try:
        raise ValueError("kaboom")
    except ValueError as exc:
        text = h.ns["_describe"](exc)
    lines = text.splitlines()
    assert lines[0] == "ValueError: kaboom", lines[:1]
    assert lines.count("ValueError: kaboom") == 1, text
    assert any(l.startswith("Traceback") for l in lines), text


def test_a_wsgi_head_answers_at_its_first_item_and_closes_the_body(h):
    """K13, L27's WSGI twin: a HEAD to a lazily produced body, on a pool
    thread that would stream its GET, is answered at the body's first item
    with no length, and the body is closed -- its `finally` runs. HEAD used
    to take the buffered path and join the whole iterable: for a body that
    never ends, never. Bounded here (1000 items) so the old path fails
    rather than hangs."""
    produced, closed = [0], []

    class Endless:
        # An iterable with its own close(), held by the test: generator
        # finalization cannot stand in for the call PEP 3333 requires.
        def __iter__(self):
            for _ in range(1000):
                produced[0] += 1
                yield b"data: tick\n\n"

        def close(self):
            closed.append(True)

    body_obj = Endless()

    def app(environ, start_response):
        start_response("200 OK", [("Content-Type", "text/event-stream")])
        return body_obj

    saved = h.ns["_app"]
    h.ns["_app"] = app
    h.ns["set_stream_capable"](True)
    try:
        status, headers, body, streaming = h.ns["_run_wsgi"](
            {"REQUEST_METHOD": "HEAD"}, b"")
    finally:
        h.ns["set_stream_capable"](False)
        h.ns["_app"] = saved
    assert produced[0] == 1, "the HEAD drained %d items" % produced[0]
    assert closed == [True], "the body was not closed"
    assert body == b"" and streaming is False, (body[:40], streaming)
    assert status == "200 OK", status
    assert not any(n.lower() == "content-length" for n, _ in headers), headers


def test_a_socket_hears_its_clients_close_code(h):
    """L28: the disconnect a socket's application hears carries the code its
    client closed with, when the loop parsed one. It was 1006 for every
    disconnect, where uvicorn passes the client's own (1001 for a tab closed,
    1000 for a clean close)."""
    h.job(0, "wsexcept")
    h.settle()
    h.disconnect(0, 1001)
    h.settle()
    assert h.cleanups == [1001], h.cleanups


def _logs(h, text):
    return [e for e in h.events if e[0] == "log" and text in e[2]]


def test_background_work_inside_the_grace_finishes(h):
    """Review focus 1: background work still running when the drain begins,
    and finishing inside its grace, is left to finish -- neither cancelled
    with the sockets at _WS_DRAIN_GRACE nor at the pill."""
    h.ns["_WS_DRAIN_GRACE"] = 0.02
    h.ns["_HTTP_DRAIN_GRACE"] = 0.6
    h.job(0, "latebg")
    h.settle()
    gather = h.loop.create_task(h.ns["_gather_in_flight"]())
    h.loop.call_later(0.1, h.release.set)
    h.run(asyncio.wait_for(gather, 3.0))
    assert h.latebg_done, "background work inside the grace was cut short"
    assert not _logs(h, "cancelled"), _logs(h, "cancelled")


def test_a_task_that_swallows_its_cancellation_does_not_hold_the_drain(h):
    """Review focus 2: a task that catches its CancelledError and keeps going
    is waited on for _CANCEL_GRACE after its cancellation, then left behind
    and named -- never waited on for as long as it runs."""
    h.ns["_WS_DRAIN_GRACE"] = 0.01
    h.ns["_HTTP_DRAIN_GRACE"] = 0.05
    h.ns["_CANCEL_GRACE"] = 0.05
    h.job(0, "swallow")
    h.settle()
    h.run(asyncio.wait_for(h.ns["_gather_in_flight"](), 3.0))
    assert len(_logs(h, "cancelled 1 task")) == 1, h.events[-3:]
    assert len(_logs(h, "still running after their cancellation")) == 1, h.events[-3:]


def test_a_task_left_behind_never_reaches_the_port(h):
    """PR 6 review C1: once the drain has stopped the loop the Mojo side frees
    its executor state, and lifespan shutdown steps this loop again -- so a
    task the drain left behind that answered then wrote into freed memory
    (a segmentation fault, 3 of 3). Nothing reaches the port after the stop."""
    h.ns["_WS_DRAIN_GRACE"] = 0.01
    h.ns["_HTTP_DRAIN_GRACE"] = 0.05
    h.ns["_CANCEL_GRACE"] = 0.05
    h.job(0, "swallowlate")
    h.settle()
    h.pill()
    assert h.run_until_stopped(3.0), "the drain never stopped the loop"
    mark = len(h.events)
    h.settle(passes=400)    # lifespan shutdown's turn: the task answers now
    late = [e for e in h.events[mark:] if len(e) > 1 and e[1] == 0]
    assert not late, "a task left behind reached the port: %r" % (late,)


def test_the_drain_runs_once(h):
    """PR 6 review I2: a pill can arrive twice -- macOS reports the lane's
    close after it as a second -- and two drains, each ending on its own
    timer, let the later one stop the loop inside lifespan shutdown."""
    h.ns["_WS_DRAIN_GRACE"] = 0.01
    h.ns["_HTTP_DRAIN_GRACE"] = 0.05
    h.ns["_CANCEL_GRACE"] = 0.05
    h.job(0, "swallow")
    h.settle()
    # Two pills, explicitly: a lane's close reads as one on macOS and not on
    # Linux (datagram sockets there report no EOF), so relying on the close
    # left the rule untested on Linux CI.
    h.pill()
    h.pill()
    assert h.run_until_stopped(3.0), "the drain never stopped the loop"
    assert len(_logs(h, "cancelled 1 task")) == 1, [e for e in h.events if e[0] == "log"]


def test_an_eager_stream_is_still_cancelled_at_its_disconnect(h):
    """PR 6 review I3: under an eager task factory the task's first step --
    which registers its stream -- runs inside create_task, so a pop of the
    slot's stream-task entry AFTER create_task took the live stream's own
    entry, and its disconnect cancelled nothing."""
    h.loop.set_task_factory(asyncio.eager_task_factory)
    h.job(0, "bytes1024")
    h.settle()
    assert h.kinds(0)[:1] == ["stream_start"], h.kinds(0)
    task = h.ns["_exec_slot_task"][0]
    h.disconnect(0)
    h.settle()
    assert task.done(), "the stream's task was not cancelled at its disconnect"


def test_an_eager_long_poll_still_hears_its_disconnect(h):
    """The disconnect-future half of the rule above: `spawn` drops the
    slot's disconnect future BEFORE `create_task`, too.

    Under an eager task factory a request that parks in receive() in its
    first step registers its own disconnect future on the slot inside
    `create_task`. Dropped after it, the future `spawn` took was the
    request's own: its client's departure resolved nothing, and the request
    stayed parked in receive() with its client gone. A request that does
    not stream is not cancelled at its disconnect, so that future is all
    that can tell it."""
    h.loop.set_task_factory(asyncio.eager_task_factory)
    h.job(0, "longpoll")
    h.settle()
    task = h.ns["_exec_slot_task"].get(0)
    assert task is not None and not task.done() and not h.heard, (
        "the long poll is not parked in receive(): %r" % (h.kinds(0),))
    h.disconnect(0)
    h.settle()
    heard = [msg for t, msg in h.heard if t is task]
    assert heard == ["http.disconnect"], (
        "a request parked in receive() in its first step never heard its "
        "own client leave: %r" % (heard,))
    assert task.done(), "the long poll outlived its disconnect"


def test_an_eager_stream_does_not_take_the_previous_connections_task(h):
    """B29: a stream begun in an eager first step is its own task's.

    Under an eager task factory that step runs inside `spawn`'s
    `create_task`, before `spawn` records the new task as the slot's owner,
    and the switch to streaming took the task to mark from that record. On
    a slot recycled in one batch the record still named the previous
    connection's task, still ending. So the new stream's streaming mark and
    cancellable task went to that task: the new stream's own client left
    and nothing ended it, and when the shutdown drain cancelled it at last,
    its done-callback, finding no stream on it, reported an error for the
    slot after the stream's head. All three are checked, and named
    together when they fail."""
    h.loop.set_task_factory(asyncio.eager_task_factory)
    h.job(0, "bytes1024")
    h.settle()
    first = h.ns["_exec_slot_task"].get(0)
    assert first is not None and h.kinds(0)[:1] == ["stream_start"], (
        "the first stream did not start: %r" % (h.kinds(0),))
    # One batch: the first stream's client leaves, and the next connection's
    # request, which streams in its first step, lands on the recycled slot
    # while the first stream's task is still ending.
    h.disconnect(0)
    h.job(0, "bytes1024")
    h.settle()
    assert h.kinds(0).count("stream_start") == 2, (
        "the second stream did not start on the slot: %r" % (h.kinds(0),))
    second = h.ns["_exec_slot_task"].get(0)
    assert second is not None and second is not first, (
        "the slot's owner record does not name the second stream's task: %r"
        % (second,))
    head = len(h.events)
    wrong = []
    marked = getattr(second, "_m0_streaming", False)
    recorded = h.ns["_exec_stream_tasks"].get(0)
    if not marked or recorded is not second:
        wrong.append("its streaming mark %s on its own task and its stream "
                     "task is %s" % (
                         "is" if marked else "is not",
                         "its own" if recorded is second
                         else "the previous connection's" if recorded is first
                         else "none" if recorded is None else repr(recorded)))
    h.disconnect(0)
    h.settle()
    if not second.done():
        wrong.append("it outlived its own client's disconnect")
    # What the shutdown drain does to a task still running.
    h.ns["_WS_DRAIN_GRACE"] = 0.01
    h.ns["_HTTP_DRAIN_GRACE"] = 0.05
    h.ns["_CANCEL_GRACE"] = 0.05
    h.run(asyncio.wait_for(h.ns["_gather_in_flight"](), 3.0))
    h.settle(passes=5)
    late = [e[0] for e in h.events[head:]
            if len(e) > 1 and e[1] == 0 and e[0] in ("err", "done")]
    if late:
        wrong.append("the slot was answered after its stream's head: %r"
                     % (late,))
    assert not wrong, (
        "a stream begun in an eager first step on a recycled slot: "
        + "; ".join(wrong))


def test_an_application_error_is_described_once(h):
    """PR 6 review M6: an application's exception class is qualified by its
    module in the traceback's last line, and a note follows it; neither is
    said twice."""
    cls = type("PaymentFailed", (Exception,), {"__module__": "myapp.errors"})
    # Built at run time: the traceback quotes this file's source lines, and
    # a literal there would be counted too.
    msg, note = "card " + "declined", "while " + "charging"
    try:
        raise cls(msg)
    except Exception as exc:
        exc.add_note(note)
        text = h.ns["_describe"](exc)
    assert text.count("card declined") == 1, text
    assert text.count("while charging") == 1, text


def test_a_wsgi_head_to_a_body_that_produces_nothing_measures_write(h):
    """PR 6 review M7: a lazy body that yields only empty chunks is the GET's
    buffered case, with a measured length of what write() produced; its
    HEAD returns the same bytes for the gateway to measure."""
    def app(environ, start_response):
        write = start_response("200 OK", [("Content-Type", "text/plain")])
        write(b"written-body")

        def gen():
            yield b""
            yield b""
        return gen()

    saved = h.ns["_app"]
    h.ns["_app"] = app
    h.ns["set_stream_capable"](True)
    try:
        _, _, body, streaming = h.ns["_run_wsgi"]({"REQUEST_METHOD": "HEAD"}, b"")
    finally:
        h.ns["set_stream_capable"](False)
        h.ns["_app"] = saved
    assert body == b"written-body" and streaming is False, (body, streaming)


def test_an_inverted_disconnect_follows_the_messages_before_it(h):
    """M0_INVERTED tells the shim of a disconnect by a direct call, while the
    connection's last message is still a datagram on the submit channel:
    the direct call used to overtake it, and the application lost what its
    client sent last. The channel is drained first."""
    h.job(0, "wslog")
    h.settle()
    h.ws_message(0, "last-words")          # still in the socket: not settled
    h.ns["_exec_on_disconnect_direct"](0, 1001)
    h.settle()
    assert h.ws_log == [("msg", "last-words"), ("disc", 1001)], h.ws_log


def test_a_stop_read_by_a_flush_starts_the_drain(h):
    """B20 (SPEC L8): under M0_INVERTED the pass a flush runs can be the one
    that reads the shutdown pipe, and that pass has begun the drain -- the
    listener closed, the pipe no longer watched -- so no later pass will see
    the stop. The flush reports it and the shim starts the drain from there.
    Here `pass_` never reports it, which is what every pass of an inverted
    server said once the flush had stored its stale copy of the executor's
    state back over the drain's record: the loop idled for ever, its tick
    firing into passes that saw nothing (CI, macOS, about 2 in 100). The
    guard outlasts two ticks, so a drain that only a later pass could start
    fails here rather than passing late."""
    quiet_r, quiet_w = socket.socketpair()
    fired = []

    def expire():
        fired.append(True)
        h.loop.stop()

    try:
        h.flush_stops = True
        # Any event arms a flush, as a completion does after a pass.
        h.loop.call_soon(h.ns["_exec_put"], ("log", -1, "a flush reads the stop"))
        guard = h.loop.call_later(2.5, expire)
        h.ns["run_forever_inverted"](quiet_r.fileno())
        guard.cancel()
    finally:
        quiet_r.close()
        quiet_w.close()
    assert not fired, "the drain did not start from the flush that read the stop"
    assert h.drain_steps >= 1 and h.drain_finished, (h.drain_steps, h.drain_finished)


def _first_steps(h):
    """Give `h` an application that records each request's first step and
    answers once `h.gate` is set. Returns the list of first steps."""
    steps = []

    async def app(scope, receive, send):
        steps.append(scope["query_string"])
        await h.gate.wait()
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"ok"})

    h.ns["_app"] = app
    return steps


def test_a_hold_stamp_clears_behind_every_first_step(h):
    """E51: the port stamps accept sharing's page as it hands the loop a
    request, and clears it when the shim says the loop has come round behind
    that request's first step. A flush queued AHEAD of a request has seen
    none of it: cleared there, the stamp is gone before a view that blocks
    has begun, and the worker is handed connections all the while. One with
    some behind it and some ahead moves the stamp (owed 1). The last clears
    it (owed 0) though no request has sent anything, or an idle worker with
    a long poll open would read as held."""
    steps = _first_steps(h)
    rounds = []
    h.ns["_marks"][0] = True

    def flush_round(owed):
        rounds.append((owed, len(steps)))
        return False

    h.flush_round = flush_round

    async def scenario():
        for behaviour in ("one", "two"):
            h.jobs.append(behaviour)
        # A flush with nothing before it, then two requests in the same turn.
        h.ns["_exec_put"](("log", -1, "arms a flush ahead of both"))
        h.ns["_exec_put"](("job", 0))
        h.ns["_exec_put"](("job", 1))
        await asyncio.sleep(0.02)
        assert rounds == [(0, 2)], rounds
        # A flush behind the third request and ahead of the fourth.
        rounds.clear()
        for behaviour in ("three", "four"):
            h.jobs.append(behaviour)
            h.ns["_exec_put"](("job", len(steps) + len(h.jobs) - 1))
        await asyncio.sleep(0.02)
        assert rounds == [(1, 3), (0, 4)], rounds
        h.gate.set()
        await asyncio.sleep(0.02)

    h.loop.run_until_complete(scenario())


def _inverted_turns(h, on_backend):
    """Run the inverted loop with one pass that hands over a request, from
    the backend's descriptor when `on_backend` and from the tick otherwise,
    with a flush already queued ahead of it in the first case. Returns the
    flushes as (which, first steps seen), stopping at the first `flush`."""
    steps = _first_steps(h)
    turns = []
    owed = [False]
    left, right = socket.socketpair()
    left.setblocking(False)

    def hand_over():
        if steps or owed[0]:
            return False
        if on_backend:
            left.recv(1)
        h.jobs.append("one")
        h.dispatch(("job", 0))
        owed[0] = True
        return 2

    def flush():
        if not h.gate.is_set():
            turns.append(("flush", len(steps)))
        owed[0] = False
        h.gate.set()  # the drain waits for the request, whose answer flushes
        return True  # the stop, which ends the run

    def flush_behind():
        turns.append(("behind", len(steps)))
        return 2

    h.pass_, h.flush, h.flush_behind = hand_over, flush, flush_behind
    guard = h.loop.call_later(2.5, h.loop.stop)
    try:
        if on_backend:
            right.send(b"x")
            # Runs before the backend's reader in the loop's first turn.
            h.loop.call_soon(h.ns["_exec_put"],
                             ("log", -1, "arms a flush ahead of the pass"))
        h.ns["run_forever_inverted"](left.fileno())
    except RuntimeError:
        # The guard stopped the loop: `turns` says how far it got.
        pass
    finally:
        guard.cancel()
        left.close()
        right.close()
    return turns


def test_an_inverted_flush_ahead_of_a_request_leaves_its_turn_owed(h):
    """E51: under M0_INVERTED the loop's own pass is the stamp, and `flush`
    says the application has had its turn. A flush queued before the pass
    that handed the request over runs before that request does, so the shim
    calls `flush_behind`, which leaves the turn owed, and queues another."""
    turns = _inverted_turns(h, on_backend=True)
    assert turns == [("behind", 0), ("flush", 1)], turns


def test_an_inverted_tick_that_hands_a_request_over_is_followed_by_a_flush(h):
    """E51: the tick's pass arms no flush for its own sake. One that handed
    a request over must, or the turn stays owed until something else
    happens, and an idle worker reads as held."""
    turns = _inverted_turns(h, on_backend=False)
    assert turns == [("flush", 1)], turns


def test_the_serving_run_keeps_a_thread_pools_threads(h):
    """L37: anyio ends each thread of its pool with the task it calls the
    root, and finds that task by the done-callback `run_until_complete`
    leaves. The serving run is one such call, so the root outlives every
    request. Under a bare `run_forever` the root was the calling task: here,
    two tasks one after the other, each asking the pool which thread it got.
    Kept, they get the same thread; rebuilt, the first task's end stopped
    its thread and the second got another. Starlette runs every `def`
    handler this way, so the difference was a thread started and ended per
    request."""
    import threading

    import anyio.to_thread

    got = []
    fired = []

    async def one():
        got.append(await anyio.to_thread.run_sync(threading.current_thread))

    async def both():
        await h.loop.create_task(one())
        # The first task's done-callbacks run an iteration after it ends:
        # that is where a thread bound to it is told to stop.
        await asyncio.sleep(0.05)
        await h.loop.create_task(one())
        h.ns["_stop_serving"]()

    def expire():
        fired.append(True)
        h.loop.stop()

    h.loop.call_soon(lambda: got.append(h.loop.create_task(both())) and None)
    guard = h.loop.call_later(5.0, expire)
    try:
        h.ns["run_forever"]()
    except RuntimeError:
        # The guard stopped a run its root task had not finished.
        pass
    guard.cancel()
    threads = [t for t in got if isinstance(t, threading.Thread)]
    assert not fired, "the serving run did not end when it was told to stop"
    assert len(threads) == 2, threads
    assert threads[0] is threads[1], (
        "the second request's pool call ran on a new thread: the first "
        "request's end stopped its own"
    )


def test_a_head_leaves_when_it_is_sent_not_at_the_first_body(h):
    """L40: a response still without a body one loop iteration after its
    head is a stream from then on, and its head has gone. Answered at the
    first body, a stream nobody had written to had no head, counted as a
    request in flight, and its client left unheard. A response whose body
    follows its head at once is one completion, as it was."""
    h.job(0, "plain")
    h.settle()
    assert h.kinds(0) == ["done"], (
        "a response whose body follows its head was not one completion: %r"
        % (h.kinds(0),))
    h.job(1, "silent")
    h.settle()
    assert h.kinds(1) == ["stream_start"], (
        "the head of a stream with no body yet did not leave: %r"
        % (h.kinds(1),))
    owner = h.ns["_exec_slot_task"].get(1)
    assert getattr(owner, "_m0_streaming", False), (
        "the stream's owner is not marked streaming")
    h.disconnect(1)
    h.settle()
    assert owner.done(), (
        "the application went on after its stream's client left")
    assert 1 not in h.ns["_exec_slot_task"], (
        "the departed client's request did not release its slot")
    h.job(2, "latebody")
    h.settle()
    assert h.kinds(2) == ["stream_start", "stream_chunk", "stream_end"], (
        "a body that came after a wait was not sent as produced: %r"
        % (h.kinds(2),))
    # A declared length is not an open stream: one completion, whole.
    h.job(4, "latesized")
    h.settle()
    assert h.kinds(4) == ["done"], (
        "a response that declared its length was streamed: %r"
        % (h.kinds(4),))
    # Its head has gone, so an error after it cannot become a 500: the
    # stream is aborted, and the client reads a truncated response.
    h.loop.set_exception_handler(lambda loop, ctx: None)
    h.job(3, "lateraise")
    h.settle()
    assert h.kinds(3)[:2] == ["stream_start", "stream_abort"], (
        "an error after a head that had left was not an abort: %r"
        % (h.kinds(3),))


def test_a_head_that_cannot_be_read_fails_its_own_request_alone(h):
    """L40: a head still without a body is looked at in the loop
    iteration's flush. One the shim cannot read -- a header that is not a
    (name, value) pair -- fails its own request, answered 500, and every
    later answer still leaves. Raised inside the flush, it left the flush
    marked armed for good: no completion on the worker was announced to
    the loop again."""
    h.loop.set_exception_handler(lambda loop, ctx: None)
    h.job(0, "badhead")
    h.settle()
    assert not h.ns["_flush_armed"][0], (
        "a head that could not be read left the flush armed")
    kinds = h.kinds(0)
    assert kinds and kinds[-1] == "err" and "done" not in kinds and (
        "stream_start" not in kinds), (
        "a head that could not be read was not answered as an error: %r"
        % (kinds,))
    before = h.flushes
    h.job(1, "plain")
    h.settle()
    assert h.kinds(1) == ["done"], h.kinds(1)
    assert h.flushes > before, (
        "no flush ran for the answer after a head that could not be read")


def test_a_body_longer_than_its_declared_length_is_refused_at_its_send(h):
    """L41: a stream whose head declared a Content-Length sends that many
    bytes and no more. The send that would pass it raises, as uvicorn's
    does, and the stream is aborted. The loop trimmed the excess instead,
    without returning its credit, so a FileResponse over a file that grew
    waited for ever once a window's worth had been trimmed."""
    h.loop.set_exception_handler(lambda loop, ctx: None)
    h.job(0, "overrun")
    h.settle()
    sent = b"".join(e[2] for e in h.events
                    if e[0] == "stream_chunk" and e[1] == 0)
    assert sent == b"abcd", (
        "a stream sent %r past the 4 bytes it declared" % (sent,))
    assert h.overrun_errors and "longer than" in h.overrun_errors[0], (
        "the send that passed the declared length did not raise: %r"
        % (h.overrun_errors,))
    kinds = h.kinds(0)
    assert "stream_abort" in kinds and "stream_end" not in kinds, (
        "an overrunning stream was not aborted: %r" % (kinds,))


def test_a_peer_that_finished_sending_is_heard_and_still_answered(h):
    """L42: the client of a request in flight has sent its FIN. A handler
    parked in receive() hears http.disconnect, as under uvicorn; nothing
    is cancelled and the task is not marked gone, so the answer it then
    sends is delivered -- a half-close is not a departure."""
    h.job(0, "longpoll")
    h.settle()
    owner = h.ns["_exec_slot_task"].get(0)
    assert owner is not None and not owner.done()
    h.disconnect(0, h.ns["_PEER_FINISHED"])
    h.settle()
    assert [kind for task, kind in h.heard if task is owner] == [
        "http.disconnect"], "the parked receive() did not hear the notice"
    assert not getattr(owner, "_m0_disconnected", False), (
        "the notice marked a connection gone that is still owed its answer")
    # A handler that was not listening is not disturbed: it answers. Its
    # body waits on the gate, so the notice lands between its head and
    # its body however slow the runner (a 10 ms sleep there lost the race
    # on a macOS CI runner, 2026-12-08).
    h.job(1, "gatedsized")
    h.settle()
    assert h.kinds(1) == [], "the late body had already been sent"
    h.disconnect(1, h.ns["_PEER_FINISHED"])
    h.settle()
    # A departure does not cancel a handler that has not begun to stream:
    # it marks it gone, and the mark is the difference to look for.
    pending = h.ns["_exec_slot_task"].get(1)
    assert pending is not None and not pending.done() and not getattr(
        pending, "_m0_disconnected", False), (
        "the notice marked a handler gone that was still producing its answer")
    h.gate.set()
    h.settle()
    assert h.kinds(1) == ["done"], (
        "a request whose peer had finished sending was not answered: %r"
        % (h.kinds(1),))


def test_a_stream_whose_peer_finished_sending_is_told_and_goes_on(h):
    """A45: the client of a stream has sent its FIN, which a client that is
    still reading does too. An application that is not listening streams to
    the end, its task neither cancelled nor marked gone. One listening
    beside its stream hears http.disconnect, as under uvicorn; when it
    stops for that, what it sent is a body cut short, so the stream is
    aborted: ended, a client still reading would take it for the whole."""
    h.job(0, "gatedstream")
    h.settle()
    assert h.kinds(0) == ["stream_start", "stream_chunk"], h.kinds(0)
    owner = h.ns["_exec_slot_task"].get(0)
    h.disconnect(0, h.ns["_PEER_FINISHED"])
    h.settle()
    assert not owner.done(), (
        "a client that finished sending had its stream cancelled")
    assert not getattr(owner, "_m0_disconnected", False), (
        "the notice marked a stream gone that is still owed its client")
    h.gate.set()
    h.settle()
    assert h.kinds(0) == [
        "stream_start", "stream_chunk", "stream_chunk", "stream_end"], (
        "a stream whose client had finished sending was not finished: %r"
        % (h.kinds(0),))

    h.job(1, "listen")
    h.settle()
    owner = h.ns["_exec_slot_task"].get(1)
    h.disconnect(1, h.ns["_PEER_FINISHED"])
    h.settle()
    assert [kind for task, kind in h.heard if task is owner] == [
        "http.disconnect"], (
        "the listener beside a stream did not hear its client finish")
    assert h.kinds(1)[-1] == "stream_abort", (
        "a stream stopped because its client had left was ended as whole: %r"
        % (h.kinds(1),))


def test_an_application_told_its_client_left_owes_no_response(h):
    """L46: Django's ASGIHandler ends without a response when receive() says
    http.disconnect. That was logged as an application error, answered 500
    and counted as one. It is neither, and its job still completes, once."""
    # The client closed, which the loop first reads as a peer that has
    # finished sending; then one the loop has closed.
    for slot, code in ((0, h.ns["_PEER_FINISHED"]), (1, 0)):
        h.job(slot, "longpoll")
        h.settle()
        h.disconnect(slot, code)
        h.settle()
        assert h.kinds(slot) == ["unanswered"], (
            "told its client had left (code %d), the application's silence "
            "became %r" % (code, h.kinds(slot)))
    # One that asks only after the loop has closed its client.
    h.job(2, "lateask")
    h.settle()
    h.disconnect(2)
    h.settle()
    assert h.kinds(2) == [], "it ended before it asked: %r" % (h.kinds(2),)
    h.gate.set()
    h.settle()
    assert h.kinds(2) == ["unanswered"], (
        "told at a later receive(), the application's silence became %r"
        % (h.kinds(2),))


def test_an_application_that_answers_nobody_untold_is_an_error(h):
    """L46's other side: an application that ends without a response and was
    never told its client had left is broken, and the log says so."""
    h.job(0, "noanswer")
    h.settle()
    errs = [e[2] for e in h.events if e[0] == "err" and e[1] == 0]
    assert h.kinds(0) == ["err"] and "http.response.start" in errs[0], (
        "an application that answered nothing was not reported: %r"
        % (h.kinds(0),))


def test_the_publisher_keeps_what_the_fasthtml_page_says(h):
    """L38's page states three facts about `scope["state"]["m0"]` no served
    phase reaches: a frame over 64 KB raises, a subscriber more than its
    queue behind loses the oldest frame, and leaving a subscription through
    `async with` ends it."""
    m0 = h.ns["_M0Broadcast"]()
    subs = h.ns["_m0_subs"]
    dispatch = h.ns["_m0_dispatch"]

    assert m0.publish("live", "x" * 60000) == -1  # no counter here; sent
    try:
        m0.publish("live", "x" * 65536)
    except ValueError:
        pass
    else:
        raise AssertionError("a frame over 64 KB was published")

    async def run():
        async with m0.subscribe("live", max_queue=3) as frames:
            assert "live" in subs, "a subscription registered nothing"
            for n in range(5):
                dispatch(n, "live", b"%d" % n)
            got = [await frames.__anext__() for _ in range(3)]
            assert got == [(2, b"2"), (3, b"3"), (4, b"4")], got
        assert "live" not in subs, "a subscription outlived its `async with`"

    h.loop.run_until_complete(run())


def test_work_scheduled_at_import_is_refused_by_name(h):
    """L26: a module that calls asyncio.create_task at import cannot load --
    m0serve imports an application outside any running loop, as uvicorn does
    without --reload -- and the load failure names what the module did and
    the fix. Any OTHER RuntimeError keeps its own words: the name is for
    asyncio's "no loop" only."""
    import importlib
    import tempfile
    import warnings

    names = ("m0_probe_import_task", "m0_probe_import_other")
    sources = (
        "import asyncio\n"
        "async def _tick():\n"
        "    pass\n"
        "_t = asyncio.create_task(_tick())\n"
        "app = None\n",
        "raise RuntimeError('database is locked')\n",
    )
    with tempfile.TemporaryDirectory() as tmp:
        for name, text in zip(names, sources):
            with open(os.path.join(tmp, name + ".py"), "w") as f:
                f.write(text)
        sys.path.insert(0, tmp)
        importlib.invalidate_caches()
        got = []
        try:
            # The coroutine create_task was handed is never awaited, which
            # is the point; its RuntimeWarning is not this test's output --
            # and the filter is scoped, so later tests keep their warnings.
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", RuntimeWarning)
                for name in names:
                    try:
                        h.ns["detect_spec"](name, "app")
                    except RuntimeError as e:
                        got.append(str(e))
                    else:
                        got.append(None)
        finally:
            sys.path.remove(tmp)
            for name in names:
                sys.modules.pop(name, None)
    named, other = got
    assert named is not None, "a module that create_task'd at import loaded"
    assert "scheduled asyncio work at import" in named, named
    # The fix named must exist in the framework it is named for: Starlette
    # 1.x has no on_startup (only lifespan=); FastHTML still takes both.
    assert "FastHTML: on_startup=[...] or lifespan=..." in named, named
    assert "Starlette and FastAPI: lifespan=..." in named, named
    assert "Starlette and FastHTML" not in named, named
    assert "Traceback (most recent call last)" in named, named
    assert other is not None and "database is locked" in other, other
    assert "scheduled asyncio work" not in other, other


TESTS = [
    test_a_stale_task_does_not_wipe_its_successors_slot_state,
    test_a_finished_owner_does_clean_its_slot,
    test_a_disconnected_owner_does_clean_its_slot,
    test_a_lingering_task_does_not_end_its_successors_stream,
    test_a_successor_does_not_inherit_its_predecessors_disconnect,
    test_a_stale_ack_cannot_inflate_the_successors_window,
    test_a_websocket_successor_does_not_inherit_its_predecessors_disconnect,
    test_a_successors_receive_does_not_hear_its_predecessors_disconnect,
    test_a_websocket_successors_receive_does_not_hear_its_predecessors_disconnect,
    test_a_websocket_recycle_forgets_the_predecessors_accept,
    test_a_websocket_send_waits_for_its_window,
    test_a_stream_sent_from_a_child_task_marks_the_owner,
    test_an_eager_stream_sent_from_a_child_task_marks_the_owner,
    test_a_gone_sockets_hook_can_send_to_the_others,
    test_a_stale_socket_send_never_reaches_the_slots_next_client,
    test_a_send_from_a_finished_socket_is_refused,
    test_a_stale_stream_send_never_reaches_the_slots_next_response,
    test_a_socket_disconnect_reaches_the_app_through_receive,
    test_a_receive_after_the_disconnect_says_so_again,
    test_the_drain_ends_a_socket_blocked_outside_receive,
    test_a_response_is_answered_at_its_final_body,
    test_a_stream_ends_at_its_final_body,
    test_an_error_after_the_final_body_keeps_the_apps_response,
    test_an_error_before_the_response_is_logged_with_its_traceback,
    test_a_late_error_is_logged_with_its_traceback,
    test_a_socket_whose_app_raises_closes_with_1011,
    test_a_disconnect_that_escapes_the_app_is_not_an_error,
    test_a_socket_the_app_closed_refuses_its_kept_send,
    test_a_socket_the_app_closed_does_not_close_the_next_client,
    test_a_second_close_is_not_a_rejection,
    test_a_receive_after_the_apps_own_close_is_a_disconnect,
    test_a_leftover_task_never_answers_the_slots_next_request,
    test_receive_after_the_response_is_a_disconnect,
    test_a_gone_socket_is_not_charged_for_the_room_it_woke_to,
    test_a_gone_stream_is_not_charged_for_the_room_it_woke_to,
    test_streams_nobody_reads_hold_up_no_other,
    test_the_channel_holds_what_fits_and_no_more,
    test_room_in_the_channel_is_noticed_without_an_ack,
    test_an_ack_ends_the_wait_for_the_channel_at_once,
    test_one_turn_sends_so_much_and_no_more,
    test_a_turn_wakes_no_more_than_can_use_it,
    test_a_send_waits_for_one_turn_at_most,
    test_a_wait_that_was_cancelled_does_not_end_the_turns,
    test_a_stream_alone_on_its_loop_gives_way_to_nobody,
    test_an_ack_begins_a_turn,
    test_two_sends_are_not_charged_for_the_same_room,
    test_a_stale_stream_send_is_a_no_op_after_the_next_owner_cleans_the_slot,
    test_a_finished_background_task_leaves_the_next_stream_alone,
    test_a_gone_streams_final_body_does_not_end_the_next_stream,
    test_a_body_after_the_final_body_answers_nothing,
    test_a_head_is_answered_at_its_first_streamed_body_and_never_streams,
    test_a_bodiless_status_is_answered_at_its_first_streamed_body,
    test_a_head_tells_a_listening_application_its_response_is_over,
    test_a_head_stops_an_application_that_never_listens,
    test_a_tight_producer_into_a_gone_stream_still_yields,
    test_a_gone_requests_receive_says_so_at_once,
    test_a_client_disconnect_after_the_response_is_not_logged,
    test_an_eager_task_factory_still_ends_its_stream,
    test_work_scheduled_at_import_is_refused_by_name,
    test_a_body_before_its_start_leaves_no_stray_bytes,
    test_a_websocket_spawn_forgets_the_previous_connections_stream_task,
    test_an_http_spawn_forgets_the_previous_connections_stream_task,
    test_the_drain_ends_an_http_task_that_never_ends,
    test_an_error_is_described_once,
    test_a_wsgi_head_answers_at_its_first_item_and_closes_the_body,
    test_a_socket_hears_its_clients_close_code,
    test_an_inverted_disconnect_follows_the_messages_before_it,
    test_a_stop_read_by_a_flush_starts_the_drain,
    test_a_hold_stamp_clears_behind_every_first_step,
    test_an_inverted_flush_ahead_of_a_request_leaves_its_turn_owed,
    test_an_inverted_tick_that_hands_a_request_over_is_followed_by_a_flush,
    test_the_serving_run_keeps_a_thread_pools_threads,
    test_the_publisher_keeps_what_the_fasthtml_page_says,
    test_a_peer_that_finished_sending_is_heard_and_still_answered,
    test_a_stream_whose_peer_finished_sending_is_told_and_goes_on,
    test_an_application_told_its_client_left_owes_no_response,
    test_an_application_that_answers_nobody_untold_is_an_error,
    test_a_head_leaves_when_it_is_sent_not_at_the_first_body,
    test_a_head_that_cannot_be_read_fails_its_own_request_alone,
    test_a_body_longer_than_its_declared_length_is_refused_at_its_send,
    test_background_work_inside_the_grace_finishes,
    test_a_task_that_swallows_its_cancellation_does_not_hold_the_drain,
    test_a_task_left_behind_never_reaches_the_port,
    test_the_drain_runs_once,
    test_an_eager_stream_is_still_cancelled_at_its_disconnect,
    test_an_eager_long_poll_still_hears_its_disconnect,
    test_an_eager_stream_does_not_take_the_previous_connections_task,
    test_an_application_error_is_described_once,
    test_a_wsgi_head_to_a_body_that_produces_nothing_measures_write,
]


# --- the sabotages ---------------------------------------------------------
#
# One per rule, each reverting it to the shape that shipped the bug (or, for
# the ack clamp, to the shape that has it). Applied to the extracted source,
# so nothing on disk is touched and CI can run this unattended.
#
# An entry is (rule, guarded source, reverted source, catchers). The
# catchers are the tests WRITTEN for the rule, chosen by name, docstring and
# assertion rather than by which tests happen to fail, and the rule is
# proven only when one of them fails. `--sabotage-all` lists every test
# that fails for every rule, which is where a new rule's catcher comes from:
# the test written for it. When every test that fails was written for
# something else, the rule has no test of its own yet, and naming one of
# them anyway hides that. The table's were derived that way on 2026-09-29,
# and every rule's own test was among the tests that fail for it. The two
# sources may be tuples, taken pairwise: a guard that is several checks,
# reverted together (`_combined`, below the table). Every test in TESTS is
# some entry's catcher.

SABOTAGES = [
    (
        "an application told its client left is reported for not answering",
        "            if self.told:\n",
        "            if False:\n",
        ("test_an_application_told_its_client_left_owes_no_response",),
    ),
    (
        "a parked receive() does not record that it said http.disconnect",
        "        await asyncio.shield(fut)\n        self.told = True\n",
        "        await asyncio.shield(fut)\n",
        ("test_an_application_told_its_client_left_owes_no_response",),
    ),
    (
        "a receive() after the departure does not record what it said",
        "            self.told = True\n            return {'type': 'http.disconnect'}\n",
        "            return {'type': 'http.disconnect'}\n",
        ("test_an_application_told_its_client_left_owes_no_response",),
    ),
    (
        "only a task the loop marked gone may end without a response",
        "            if self.told:\n",
        "            if _task_gone(self.task):\n",
        ("test_an_application_told_its_client_left_owes_no_response",),
    ),
    (
        "any application may end without a response",
        "            if self.told:\n",
        "            if True:\n",
        ("test_an_application_that_answers_nobody_untold_is_an_error",),
    ),
    (
        "a peer that finished sending is treated as a client that left",
        "    if code == _PEER_FINISHED:\n",
        "    if False:\n",
        ("test_a_peer_that_finished_sending_is_heard_and_still_answered",),
    ),
    (
        "a stream is not told that its client has finished sending",
        "            or owner.done()\n            or getattr(owner, '_m0_ws', False)\n",
        "            or owner.done()\n            or getattr(owner, '_m0_streaming', False)\n"
        "            or getattr(owner, '_m0_ws', False)\n",
        ("test_a_stream_whose_peer_finished_sending_is_told_and_goes_on",),
    ),
    (
        "a stream stopped by its client's leaving ends as though whole",
        "                short = self.aborted or self.told\n",
        "                short = self.aborted\n",
        ("test_a_stream_whose_peer_finished_sending_is_told_and_goes_on",),
    ),
    (
        "a response's head waits for its first body",
        "                _heads_pending.append(self)\n",
        "                pass\n",
        ("test_a_head_leaves_when_it_is_sent_not_at_the_first_body",),
    ),
    (
        "a head that cannot be sent is raised into the iteration's flush",
        "                cycle._head_failed(exc)\n",
        "                raise\n",
        ("test_a_head_that_cannot_be_read_fails_its_own_request_alone",),
    ),
    (
        "a stream may send past the length its head declared",
        "        if n > self.left:\n",
        "        if False:\n",
        ("test_a_body_longer_than_its_declared_length_is_refused_at_its_send",),
    ),
    (
        "the streaming mark goes on the current task, not the slot's owner",
        "                task = self.task\n"
        "                task._m0_streaming = True\n",
        "                task = asyncio.current_task()\n"
        "                task._m0_streaming = True\n",
        ("test_a_stream_sent_from_a_child_task_marks_the_owner",),
    ),
    (
        "a send is judged by the calling task, not the connection's",
        "    return getattr(owner, '_m0_disconnected', False) or owner.done()",
        "    import asyncio\n\n"
        "    return getattr(asyncio.current_task(), '_m0_disconnected', False)",
        ("test_a_gone_sockets_hook_can_send_to_the_others",
         "test_a_stale_socket_send_never_reaches_the_slots_next_client"),
    ),
    (
        "a finished connection is not gone",
        "    return getattr(owner, '_m0_disconnected', False) or owner.done()",
        "    return getattr(owner, '_m0_disconnected', False)",
        ("test_a_send_from_a_finished_socket_is_refused",),
    ),
    (
        "a send to a gone socket returns quietly",
        "            raise ClientDisconnected()\n"
        "        if closed[0]:",
        "            return\n"
        "        if closed[0]:",
        ("test_a_stale_socket_send_never_reaches_the_slots_next_client",
         "test_a_send_from_a_finished_socket_is_refused"),
    ),
    (
        "a disconnect is not stamped on the owning task",
        "        return\n"
        "    if owner is not None:\n"
        "        owner._m0_disconnected = True",
        "        return",
        ("test_a_lingering_task_does_not_end_its_successors_stream",),
    ),
    (
        "_task_done cleans up whoever finishes",
        "    if _exec_slot_task.get(slot) is t:",
        "    if t is not None:",
        ("test_a_stale_task_does_not_wipe_its_successors_slot_state",),
    ),
    (
        "websocket.send is not credit-gated",
        "            await _ws_spend(slot, owner, _ws_frame_bytes(len(payload)))\n"
        "            if _task_gone(owner):\n"
        "                raise ClientDisconnected()\n"
        "            _exec_put(('ws_send', slot, opcode, payload))",
        "            _exec_put(('ws_send', slot, opcode, payload))",
        ("test_a_websocket_send_waits_for_its_window",),
    ),
    (
        "a websocket window is never seeded",
        "            _exec_credits[slot] = _ASGI_CREDIT_WINDOW\n"
        "            _exec_credit_evts[slot] = asyncio.Event()\n"
        "            resolved[0] = True",
        "            resolved[0] = True",
        ("test_a_websocket_send_waits_for_its_window",),
    ),
    (
        "a disconnect cancels the socket's task",
        "    task._m0_ws = True\n",
        "    task._m0_ws = True\n    _exec_stream_tasks[slot] = task\n",
        ("test_a_socket_disconnect_reaches_the_app_through_receive",),
    ),
    (
        "a receive after the disconnect waits",
        "        if ended[0] is not None:\n",
        "        if False:\n",
        ("test_a_receive_after_the_disconnect_says_so_again",),
    ),
    (
        "the drain waits for every socket",
        "        if getattr(t, '_m0_ws', False):\n            t.cancel()\n",
        "        pass\n",
        ("test_the_drain_ends_a_socket_blocked_outside_receive",),
    ),
    (
        "a response is answered when the application returns",
        "            self.completed = True\n"
        "            body, self.chunks = b''.join(self.chunks), []\n"
        "            _exec_put(('done', self.slot, self.status, self.headers, body))",
        "            return",
        ("test_a_response_is_answered_at_its_final_body",
         "test_an_error_after_the_final_body_keeps_the_apps_response"),
    ),
    (
        "a stream is ended when the application returns",
        "                    if not _task_gone(self.task):\n"
        "                        _exec_put(('stream_end', self.slot))\n"
        "                return",
        "                    self.completed = False\n"
        "                return",
        ("test_a_stream_ends_at_its_final_body",),
    ),
    (
        "an ended stream stays cancellable",
        "                        _exec_stream_tasks.pop(self.slot, None)\n",
        "                        pass\n",
        ("test_a_stream_ends_at_its_final_body",),
    ),
    (
        "the log gets the exception's name only",
        "    return head + '\\n' + '\\n'.join(lines)",
        "    return head",
        ("test_an_error_before_the_response_is_logged_with_its_traceback",
         "test_a_late_error_is_logged_with_its_traceback"),
    ),
    (
        "an application error closes the socket with 1000",
        "                _exec_put(('ws_close', slot, 1011 if failed else 1000))",
        "                _exec_put(('ws_close', slot, 1000))",
        ("test_a_socket_whose_app_raises_closes_with_1011",),
    ),
    (
        "a client's departure is logged as an application error",
        "            if exc is not None and not isinstance(exc, ClientDisconnected):\n"
        "                _exec_put(('stream_note', slot, _describe(exc)))",
        "            if exc is not None:\n"
        "                _exec_put(('stream_note', slot, _describe(exc)))",
        ("test_a_disconnect_that_escapes_the_app_is_not_an_error",),
    ),
    (
        "a socket's own close does not end what it may send",
        "        if closed[0]:\n"
        "            # This socket's own close has gone out: nothing more may.",
        "        if False:\n"
        "            # This socket's own close has gone out: nothing more may.",
        ("test_a_socket_the_app_closed_refuses_its_kept_send",
         "test_a_second_close_is_not_a_rejection"),
    ),
    (
        "a socket's finally closes a socket it already closed",
        "            if accepted[0] and not closed[0]:",
        "            if accepted[0]:",
        ("test_a_socket_the_app_closed_does_not_close_the_next_client",),
    ),
    (
        "a socket's own close does not end its receive()",
        "            if ended[0] is None:\n"
        "                ended[0] = {\n"
        "                    'type': 'websocket.disconnect',",
        "            if False:\n"
        "                ended[0] = {\n"
        "                    'type': 'websocket.disconnect',",
        ("test_a_receive_after_the_apps_own_close_is_a_disconnect",),
    ),
    (
        "a send after the response is over still answers",
        "        if self.completed or self.task.done():\n"
        "            # The response is over",
        "        if self.completed:\n"
        "            # The response is over",
        ("test_a_leftover_task_never_answers_the_slots_next_request",),
    ),
    (
        "a body after the final body answers again",
        "        if self.completed or self.task.done():\n"
        "            # The response is over",
        "        if self.task.done():\n"
        "            # The response is over",
        ("test_a_body_after_the_final_body_answers_nothing",),
    ),
    (
        "a receive after the response waits",
        "        if self.completed or _task_gone(self.task):\n"
        "            # Answered, or gone",
        "        if _task_gone(self.task):\n"
        "            # Answered, or gone",
        ("test_receive_after_the_response_is_a_disconnect",),
    ),
    (
        "a gone request's receive waits on the slot's future",
        "        if self.completed or _task_gone(self.task):\n"
        "            # Answered, or gone",
        "        if self.completed:\n"
        "            # Answered, or gone",
        ("test_a_gone_requests_receive_says_so_at_once",),
    ),
    (
        "a connection is charged for room after it has gone",
        "    while not _task_gone(owner):\n"
        "        if _exec_credits[slot] < nbytes:\n",
        "    if _task_gone(owner):\n"
        "        return False\n"
        "    while True:\n"
        "        if _exec_credits[slot] < nbytes:\n",
        ("test_a_gone_socket_is_not_charged_for_the_room_it_woke_to",
         "test_a_gone_stream_is_not_charged_for_the_room_it_woke_to"),
    ),
    (
        # What shipped through 1.20.0: the count every stream waits on came
        # back as the clients took the bytes, not as the loop did.
        "bytes a client has not read hold the channel's room",
        "        elif _port.queued() + nbytes > _ASGI_CHANNEL_WINDOW:\n",
        "        elif sum(_ASGI_CREDIT_WINDOW - c for c in\n"
        "                 _exec_credits.values()) + nbytes > 128 * 1024:\n",
        ("test_streams_nobody_reads_hold_up_no_other",),
    ),
    (
        "nothing waits for room in the chunk channel",
        "        elif _port.queued() + nbytes > _ASGI_CHANNEL_WINDOW:\n",
        "        elif False:\n",
        ("test_the_channel_holds_what_fits_and_no_more",),
    ),
    (
        "only an ack ends the wait for the channel",
        "        _loop.call_later(_ROOM_RETRY, _room_retry)\n",
        "        pass\n",
        ("test_room_in_the_channel_is_noticed_without_an_ack",),
    ),
    (
        "only the timer ends the wait for the channel",
        "                if evt is not None:\n"
        "                    evt.set()\n"
        "            _exec_room_evt.set()\n",
        "                if evt is not None:\n"
        "                    evt.set()\n",
        ("test_an_ack_ends_the_wait_for_the_channel_at_once",),
    ),
    (
        "a send waits for its window, then the channel, and asks neither again",
        "            await _channel_drained()\n"
        "        elif (\n",
        "            while _port.queued() + nbytes > _ASGI_CHANNEL_WINDOW:\n"
        "                await _channel_drained()\n"
        "            _exec_credits[slot] -= nbytes\n"
        "            return not _task_gone(owner)\n"
        "        elif (\n",
        ("test_two_sends_are_not_charged_for_the_same_room",),
    ),
    (
        "a turn sends whatever its tasks have",
        "            _turn[0] > _ASGI_TURN and not waited and len(_exec_slot_task) > 1\n",
        "            False\n",
        ("test_one_turn_sends_so_much_and_no_more",),
    ),
    (
        "a small send costs a turn its bytes alone",
        "            _turn[0] += nbytes + _ASGI_SEND_COST\n",
        "            _turn[0] += nbytes\n",
        ("test_one_turn_sends_so_much_and_no_more",),
    ),
    (
        "the end of a turn wakes everyone who waits",
        "    while _turn_waiters and given < _ASGI_TURN:\n",
        "    while _turn_waiters:\n",
        ("test_a_turn_wakes_no_more_than_can_use_it",),
    ),
    (
        "who has waited for a turn may have to wait again",
        "            _turn[0] > _ASGI_TURN and not waited and len(_exec_slot_task) > 1\n",
        "            _turn[0] > _ASGI_TURN and len(_exec_slot_task) > 1\n",
        ("test_a_send_waits_for_one_turn_at_most",),
    ),
    (
        "a connection alone on its loop gives way",
        "            _turn[0] > _ASGI_TURN and not waited and len(_exec_slot_task) > 1\n",
        "            _turn[0] > _ASGI_TURN and not waited\n",
        ("test_a_stream_alone_on_its_loop_gives_way_to_nobody",),
    ),
    (
        "the turn is passed to a wait that was cancelled",
        "        if not turn.done():\n"
        "            turn.set_result(None)\n",
        "        if True:\n"
        "            turn.set_result(None)\n",
        ("test_a_wait_that_was_cancelled_does_not_end_the_turns",),
    ),
    (
        "a turn that has begun is still charged for the last",
        "        _turn[0] = 0\n"
        "        while True:\n",
        "        while True:\n",
        ("test_an_ack_begins_a_turn",),
    ),
    (
        "a finished background task cleans whatever the slot holds",
        "        if _exec_slot_task.get(self.slot) is t:",
        "        if True:",
        ("test_a_finished_background_task_leaves_the_next_stream_alone",),
    ),
    (
        "a gone stream's final body still ends the stream",
        "                    if not _task_gone(self.task):\n"
        "                        _exec_put(('stream_end', self.slot))",
        "                    if True:\n"
        "                        _exec_put(('stream_end', self.slot))",
        ("test_a_gone_streams_final_body_does_not_end_the_next_stream",),
    ),
    (
        "a dropped send does not yield",
        "    # land.\n"
        "    import asyncio\n"
        "\n"
        "    await asyncio.sleep(0)",
        "    # land.\n"
        "    return",
        ("test_a_tight_producer_into_a_gone_stream_still_yields",),
    ),
    (
        "a client's departure after the response is logged",
        "            if exc is not None and not isinstance(exc, ClientDisconnected):\n"
        "                _exec_put(\n"
        "                    (\n"
        "                        'log',",
        "            if exc is not None:\n"
        "                _exec_put(\n"
        "                    (\n"
        "                        'log',",
        ("test_a_client_disconnect_after_the_response_is_not_logged",),
    ),
    (
        "the task is recorded only by spawn",
        "        if self.task is None:\n"
        "            # asyncio.eager_task_factory",
        "        if False:\n"
        "            # asyncio.eager_task_factory",
        ("test_an_eager_task_factory_still_ends_its_stream",),
    ),
    (
        "a drain ack is added rather than clamped to the window",
        "                credited = _exec_credits[slot] + n\n"
        "                if credited > _ASGI_CREDIT_WINDOW:\n"
        "                    credited = _ASGI_CREDIT_WINDOW\n"
        "                _exec_credits[slot] = credited",
        "                _exec_credits[slot] += n",
        ("test_a_stale_ack_cannot_inflate_the_successors_window",),
    ),
    (
        "a HEAD streams like a GET",
        "                if self.head or self.status < 200 or self.status in (204, 304):",
        "                if self.status < 200 or self.status in (204, 304):",
        ("test_a_head_is_answered_at_its_first_streamed_body_and_never_streams",),
    ),
    (
        "a status with no content streams",
        "                if self.head or self.status < 200 or self.status in (204, 304):",
        "                if self.head:",
        ("test_a_bodiless_status_is_answered_at_its_first_streamed_body",),
    ),
    (
        "a receive() parked before a HEAD's early answer is never woken",
        "                    if fut is not None and not fut.done():\n"
        "                        fut.set_result(True)\n"
        "                    else:\n",
        "                    if False:\n"
        "                        pass\n"
        "                    else:\n",
        ("test_a_head_tells_a_listening_application_its_response_is_over",),
    ),
    (
        "a HEAD's application that never listens is never stopped",
        "                        _loop.call_later(_HEAD_GRACE, self._stop_unheard)",
        "                        pass",
        ("test_a_head_stops_an_application_that_never_listens",),
    ),
    (
        "a body before its start is kept before it is refused",
        "            if self.status is None:\n"
        "                raise RuntimeError(\n"
        "                    'ASGI sent http.response.body before http.response.start'\n"
        "                )\n"
        "            if chunk:\n"
        "                self.chunks.append(chunk)\n",
        "            if chunk:\n"
        "                self.chunks.append(chunk)\n"
        "            if self.status is None:\n"
        "                raise RuntimeError(\n"
        "                    'ASGI sent http.response.body before http.response.start'\n"
        "                )\n"
        "            if False:\n"
        "                self.chunks.append(chunk)\n",
        ("test_a_body_before_its_start_leaves_no_stray_bytes",),
    ),
    (
        "an HTTP spawn keeps the previous connection's stream task",
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n",
        "    cycle = _Cycle(slot, body)\n",
        ("test_an_http_spawn_forgets_the_previous_connections_stream_task",),
    ),
    (
        "a WebSocket spawn keeps the previous connection's stream task",
        "    # socket's to cancel when its client leaves (PR 1 review M3).\n"
        "    _exec_stream_tasks.pop(slot, None)\n",
        "    # socket's to cancel when its client leaves (PR 1 review M3).\n",
        ("test_a_websocket_spawn_forgets_the_previous_connections_stream_task",),
    ),
    (
        "the drain waits on an HTTP task for ever",
        "        for t in pending:\n"
        "            t.cancel()\n"
        "        if pending:\n",
        "        for t in pending:\n"
        "            pass\n"
        "        if pending:\n",
        ("test_the_drain_ends_an_http_task_that_never_ends",),
    ),
    (
        "an error's summary is said twice",
        "    if end >= len(summary) and lines[end - len(summary):end] == summary:\n",
        "    if False:\n",
        ("test_an_error_is_described_once",
         "test_an_application_error_is_described_once"),
    ),
    (
        "a WSGI HEAD joins its whole body",
        "            and environ.get('REQUEST_METHOD') == 'HEAD'\n"
        "            and _lazily_produced(",
        "            and False\n"
        "            and _lazily_produced(",
        ("test_a_wsgi_head_answers_at_its_first_item_and_closes_the_body",),
    ),
    (
        "a disconnect's close code is dropped",
        "                    int.from_bytes(data[9:11], 'little') if len(data) == 11 else 0,\n",
        "                    0,\n",
        ("test_a_socket_hears_its_clients_close_code",),
    ),
    (
        "the drain starts twice",
        "    if stopping and not _exec_draining[0]:\n",
        "    if stopping:\n",
        ("test_the_drain_runs_once",),
    ),
    (
        "a task left behind reaches the port",
        "    if _exec_closed[0]:\n"
        "        return\n"
        "    stopping = _port.dispatch(ev)\n",
        "    stopping = _port.dispatch(ev)\n",
        ("test_a_task_left_behind_never_reaches_the_port",),
    ),
    (
        "background work is cancelled at the pill",
        "            rest, timeout=max(0.0, _HTTP_DRAIN_GRACE - _WS_DRAIN_GRACE)\n",
        "            rest, timeout=0\n",
        ("test_background_work_inside_the_grace_finishes",),
    ),
    (
        "background work is cancelled with the sockets",
        "        if getattr(t, '_m0_ws', False):\n"
        "            t.cancel()\n"
        "    rest = ",
        "        t.cancel()\n"
        "    rest = ",
        ("test_background_work_inside_the_grace_finishes",),
    ),
    (
        "a cancelled task is waited on for as long as it runs",
        "            _, stuck = await asyncio.wait(pending, timeout=_CANCEL_GRACE)\n",
        "            await asyncio.gather(*pending, return_exceptions=True)\n"
        "            stuck = ()\n",
        ("test_a_task_that_swallows_its_cancellation_does_not_hold_the_drain",),
    ),
    (
        "an eager stream's own entry is dropped at its spawn",
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n"
        "    task = _loop.create_task(cycle.run(scope))\n",
        "    cycle = _Cycle(slot, body)\n"
        "    task = _loop.create_task(cycle.run(scope))\n"
        "    _exec_stream_tasks.pop(slot, None)\n",
        ("test_an_eager_stream_is_still_cancelled_at_its_disconnect",),
    ),
    (
        "a WSGI HEAD's body is never closed",
        "                close()\n"
        "        # A body that produced nothing",
        "                pass\n"
        "        # A body that produced nothing",
        ("test_a_wsgi_head_answers_at_its_first_item_and_closes_the_body",),
    ),
    (
        "a HEAD to a body that produced nothing drops write()",
        "        _body = b'' if produced else b''.join(written)\n",
        "        _body = b''\n",
        ("test_a_wsgi_head_to_a_body_that_produces_nothing_measures_write",),
    ),
    (
        "an inverted disconnect overtakes the messages before it",
        "    if reader is not None:\n"
        "        reader()\n"
        "    _exec_on_disconnect(slot, code)\n",
        "    _exec_on_disconnect(slot, code)\n",
        ("test_an_inverted_disconnect_follows_the_messages_before_it",),
    ),
    (
        "a stop a flush's pass read waits for a later pass to see it",
        "    if code == 1 and not _exec_draining[0] and _exec_start_drain[0] is not None:\n"
        "        _exec_start_drain[0]()\n",
        "",
        ("test_a_stop_read_by_a_flush_starts_the_drain",),
    ),
    (
        "a flush clears the hold stamp for requests queued behind it",
        "        covered = _armed_at[0]\n",
        "        covered = _spawned[0]\n",
        ("test_a_hold_stamp_clears_behind_every_first_step",),
    ),
    (
        "nothing settles the hold stamp of requests that send nothing",
        "    if (code == 2 or _settled[0] != _spawned[0]) and not _flush_armed[0]:\n",
        "    if code == 2 and not _flush_armed[0]:\n",
        ("test_a_hold_stamp_clears_behind_every_first_step",),
    ),
    (
        "an inverted flush ends the turn of a request queued behind it",
        "        elif code == 2:\n            _behind[0] = True\n",
        "",
        ("test_an_inverted_flush_ahead_of_a_request_leaves_its_turn_owed",),
    ),
    (
        "an inverted turn left owed by a flush is never settled",
        "    if (code == 2 or _settled[0] != _spawned[0]) and not _flush_armed[0]:\n",
        "    if _settled[0] != _spawned[0] and not _flush_armed[0]:\n",
        ("test_an_inverted_flush_ahead_of_a_request_leaves_its_turn_owed",),
    ),
    (
        "an inverted tick that hands a request over arms no flush",
        "        if code == 2:\n"
        "            # Nothing else arms",
        "        if False:\n"
        "            # Nothing else arms",
        ("test_an_inverted_tick_that_hands_a_request_over_is_followed_by_a_flush",),
    ),
    (
        "the inverted loop never registers its drain starter",
        "    _exec_start_drain[0] = _start_drain\n",
        "",
        ("test_a_stop_read_by_a_flush_starts_the_drain",),
    ),
    (
        "the serving run has no root task, so a thread pool's threads end with each request",
        "    _exec_stop[0] = _loop.create_future()\n"
        "    _loop.run_until_complete(_until_stopped())\n",
        "    _loop.run_forever()\n",
        ("test_the_serving_run_keeps_a_thread_pools_threads",),
    ),
    (
        "work scheduled at import is not named",
        "    if isinstance(e, RuntimeError) and str(e).startswith(_NO_LOOP):",
        "    if False:",
        ("test_work_scheduled_at_import_is_refused_by_name",),
    ),
    # Two rules whose tests no sabotage reverted until 2026-09-29. A stream
    # ends at its final body, so its owner's release is `_Cycle.done`'s
    # completed branch rather than `_on_task_done`'s.
    (
        "a finished owner leaves its slot's state behind",
        "        if _exec_slot_task.get(self.slot) is t:\n"
        "            _exec_slot_task.pop(self.slot, None)\n"
        "            _exec_cleanup_slot(self.slot)\n",
        "        if False:\n"
        "            _exec_slot_task.pop(self.slot, None)\n"
        "            _exec_cleanup_slot(self.slot)\n",
        ("test_a_finished_owner_does_clean_its_slot",),
    ),
    (
        # The accept as the shape that shipped it: the slot's, so a new
        # handshake on a recycled slot inherits the one before it.
        "a socket's accept is kept by its slot",
        "    accepted = [False]\n",
        "    accepted = globals().setdefault('_m0_ws_accepts', {})"
        ".setdefault(slot, [False])\n",
        ("test_a_websocket_recycle_forgets_the_predecessors_accept",),
    ),
    # Two lines whose removal failed no test until 2026-09-29. The second is
    # one of two checks that drop a send to a gone stream; the other is "a
    # send after the response is over still answers", and its test passes
    # with that one reverted.
    (
        "an HTTP spawn keeps the previous connection's disconnect",
        "    _exec_disconnects.pop(slot, None)\n"
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n",
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n",
        ("test_a_successors_receive_does_not_hear_its_predecessors_disconnect",),
    ),
    (
        "a send to a gone stream reads the slot before it asks",
        "    while not _task_gone(owner):\n"
        "        if _exec_credits[slot] < nbytes:\n",
        "    while True:\n"
        "        if _exec_credits[slot] < nbytes:\n",
        ("test_a_stale_stream_send_is_a_no_op_after_the_next_owner_cleans_the_slot",),
    ),
    # Three more rules no test failed without, found beside those two: the
    # disconnect future's half of the eager-spawn rule, the socket twin of
    # the spawn pop above, and the cleanup half of `_on_task_done`'s owner
    # release.
    (
        "an eager request's own disconnect is dropped at its spawn",
        "    _exec_disconnects.pop(slot, None)\n"
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n"
        "    task = _loop.create_task(cycle.run(scope))\n",
        "    _exec_stream_tasks.pop(slot, None)\n"
        "    cycle = _Cycle(slot, body)\n"
        "    task = _loop.create_task(cycle.run(scope))\n"
        "    _exec_disconnects.pop(slot, None)\n",
        ("test_an_eager_long_poll_still_hears_its_disconnect",),
    ),
    (
        "a socket's inbox is kept by its slot",
        "    inbox = asyncio.Queue()\n"
        "    _exec_ws_inbox[slot] = inbox\n",
        "    inbox = _exec_ws_inbox.setdefault(slot, asyncio.Queue())\n",
        ("test_a_websocket_successors_receive_does_not_hear_its_predecessors_disconnect",),
    ),
    (
        "a disconnected owner leaves its slot's state behind",
        "        # Still the slot's owner: the per-slot state is this task's.\n"
        "        _exec_slot_task.pop(slot, None)\n"
        "        _exec_cleanup_slot(slot)\n",
        "        # Still the slot's owner: the per-slot state is this task's.\n"
        "        _exec_slot_task.pop(slot, None)\n",
        ("test_a_disconnected_owner_does_clean_its_slot",),
    ),
    (
        # B29, reverted to the shape that shipped it: the owner read back
        # from the slot's record, which an eager first step finds naming
        # the previous connection's task, or nothing.
        "an eager stream takes the slot's previous owner for its own",
        "                task = self.task\n"
        "                task._m0_streaming = True\n",
        "                task = _exec_slot_task.get(slot) or asyncio.current_task()\n"
        "                task._m0_streaming = True\n",
        ("test_an_eager_stream_does_not_take_the_previous_connections_task",
         "test_an_eager_stream_sent_from_a_child_task_marks_the_owner"),
    ),
    # The disconnect tag is applied as `_on_submit` reads it, so it stamps
    # the task that owns the slot THEN -- the connection it closed -- and
    # never the next connection's, whose job follows it in the same read
    # (the loop recycles a slot the instant it closes one). Deferred past
    # that read, it lands on the successor: an HTTP successor's stream is
    # cut before its end, and a socket's accept is swallowed as "already
    # gone". The shape the two successor tests were written against, a
    # disconnect kept on the SLOT, left in be2cd4c; this is the same bug
    # from the ordering side, and each test fails at its own assertion.
    (
        "a disconnect is applied after the job behind it has spawned",
        "                _exec_on_disconnect(\n"
        "                    int.from_bytes(data[1:9], 'little', signed=True),\n",
        "                _loop.call_soon(\n"
        "                    _exec_on_disconnect,\n"
        "                    int.from_bytes(data[1:9], 'little', signed=True),\n",
        ("test_a_successor_does_not_inherit_its_predecessors_disconnect",),
    ),
]


def _combined(name, rules, catchers):
    """One entry reverting every rule in `rules` together: a guard that is
    several checks, each of which alone keeps its test passing. Built from
    the entries it combines, so each anchor is spelled once and a
    re-pointed rule carries the combination with it."""
    by_name = {entry[0]: entry for entry in SABOTAGES}
    olds, news = [], []
    for rule in rules:
        _, old, new, _ = by_name[rule]
        olds += [old] if isinstance(old, str) else list(old)
        news += [new] if isinstance(new, str) else list(new)
    return (name, tuple(olds), tuple(news), catchers)


SABOTAGES += [
    # The socket half of the rule above: the same reversion, and the test
    # written for its WebSocket consequence.
    _combined(
        "a disconnect applied after its successor's spawn swallows an accept",
        ("a disconnect is applied after the job behind it has spawned",),
        ("test_a_websocket_successor_does_not_inherit_its_predecessors_disconnect",),
    ),
    # A stale `send` to a stream whose slot has a new response is dropped
    # by two checks, each with a rule and a test of its own above: the send
    # asks `_task_gone` before it reads the slot, and a response that is
    # over answers nothing. The test written for the whole -- the push hub
    # that wrote another client's private message into yara's stream --
    # fails only when both are reverted.
    _combined(
        "a stale stream send is stopped by neither of its two checks",
        ("a send to a gone stream reads the slot before it asks",
         "a send after the response is over still answers"),
        ("test_a_stale_stream_send_never_reaches_the_slots_next_response",),
    ),
]


def patched(source, old, new):
    """`source` with one entry's patch applied, or None when it does not
    apply. `old` and `new` are strings, or tuples of them taken pairwise
    for a rule reverted in several places at once (`_combined`); every
    part must match exactly once, in the source as the parts before it
    left it."""
    olds = (old,) if isinstance(old, str) else tuple(old)
    news = (new,) if isinstance(new, str) else tuple(new)
    if not olds or len(olds) != len(news):
        return None
    for part_old, part_new in zip(olds, news):
        if source.count(part_old) != 1:
            return None
        source = source.replace(part_old, part_new)
    return source


def run_suite(source, verbose=True, tests=None, first=False):
    """Each test against one source, on a Harness of its own: all of TESTS,
    or `tests`. Returns the failures as (name, exception) pairs; `first`
    stops at the first."""
    failures = []
    for test in TESTS if tests is None else tests:
        h = Harness(source)
        try:
            test(h)
        except Exception as exc:  # noqa: BLE001 - a failure is data here
            failures.append((test.__name__, exc))
            if verbose:
                print("FAIL %s" % test.__name__)
                traceback.print_exc()
        else:
            if verbose:
                print("ok   %s" % test.__name__)
        finally:
            try:
                h.close()
            except Exception:
                pass
        if first and failures:
            break
    return failures


def run_sabotages(source, whole=False, sabotages=None, tests=None):
    """Each rule reverted in turn, and proven by a test written for it.

    An entry is (name, old, new, catchers), `catchers` naming the tests in
    TESTS written for the rule. Only they run, in order, and the first to
    fail proves it. When none fails the rule is UNPROVEN, whatever else
    would, and the rest of the suite runs to say which tests did catch it.
    `whole` (`--sabotage-all`) runs every test against every rule and lists
    each rule's failures, judged by the named catchers all the same.

    Returns the names of the rules not proven. A patch that does not apply
    and a catcher TESTS does not list are among them: each is the table gone
    stale, and runs nothing."""
    sabotages = SABOTAGES if sabotages is None else sabotages
    tests = TESTS if tests is None else tests
    listed = {t.__name__: t for t in tests}
    unproven = []
    for name, old, new, catchers in sabotages:
        if isinstance(catchers, str):
            # `("test_x")` is a string, not a tuple of one.
            catchers = (catchers,)
        broken = patched(source, old, new)
        if broken is None:
            print("SABOTAGE PATCH DOES NOT APPLY: %s" % name)
            print("  the guarded lines were renamed, reformatted or removed; "
                  "update SABOTAGES in this file, or the guard is untested")
            unproven.append(name)
            continue
        strays = [c for c in catchers if c not in listed]
        if strays or not catchers:
            print("SABOTAGE CATCHER NOT IN TESTS: %s: %s"
                  % (name, ", ".join(strays) or "none named"))
            print("  name the test written for this rule as TESTS lists it, "
                  "or the guard is untested")
            unproven.append(name)
            continue
        if whole:
            failed = [n for n, _ in run_suite(broken, verbose=False,
                                              tests=tests)]
            if set(failed) & set(catchers):
                print("proven  %-58s (%d test(s) fail: %s)"
                      % (name, len(failed), ", ".join(failed)))
                idle = [c for c in catchers if c not in failed]
                if idle:
                    print("        named but passing: %s" % ", ".join(idle))
                continue
        else:
            caught = run_suite(broken, verbose=False,
                               tests=[listed[c] for c in catchers],
                               first=True)
            if caught:
                print("proven  %-58s (caught by %s)" % (name, caught[0][0]))
                continue
            failed = [n for n, _ in run_suite(
                broken, verbose=False,
                tests=[t for t in tests if t.__name__ not in catchers])]
        unproven.append(name)
        if failed:
            print("UNPROVEN %s: no named catcher fails (%s); caught only by "
                  "%s" % (name, ", ".join(catchers), ", ".join(failed)))
        else:
            print("UNPROVEN %s: the suite still passes with the rule "
                  "reverted" % name)
    return unproven


def selftest():
    """The sabotage's verdicts can fail, shown on a real rule and real tests.

    Each case is a table of one rule run through `main`, as `--sabotage` or
    `--sabotage-all` runs it, over two tests that need no loop: one written
    for the rule and one that passes with it reverted. The exit status is
    checked, the verdict's line, and which tests ran. Every failure here is
    an assertion inside a test or a refusal the harness prints, so nothing
    dies by a signal."""
    import contextlib
    import io

    listed = {t.__name__: t for t in TESTS}
    rule = "an error's summary is said twice"
    old, new = [(o, n) for name, o, n, _ in SABOTAGES if name == rule][0]
    writ = "test_an_error_is_described_once"
    other = "test_a_wsgi_head_to_a_body_that_produces_nothing_measures_write"
    # A line the shim holds once, for a part of a patch that changes
    # nothing: the other part is what the verdict turns on.
    whole_line = "def _task_gone(owner):\n"
    ran = []

    def spied(name):
        def test(h):
            ran.append(name)
            listed[name](h)
        test.__name__ = name
        return test

    tests = [spied(writ), spied(other)]
    base = [writ, other]
    proven = "proven  %-58s (caught by %s)" % (rule, writ)
    missed = ("UNPROVEN %s: no named catcher fails (%s); caught only by %s"
              % (rule, other, writ))
    cases = [
        # what the case shows, the flag, the table's one entry, the exit
        # status, lines the output must hold, and the tests run against the
        # reverted rule
        ("the first named catcher to fail proves a rule, and nothing after "
         "it runs",
         "--sabotage", (rule, old, new, (writ, other)), 0, [proven], [writ]),
        ("a later named catcher proves it when an earlier one passes",
         "--sabotage", (rule, old, new, (other, writ)), 0, [proven],
         [other, writ]),
        ("a named catcher that does not catch leaves the rule UNPROVEN, "
         "and the rest of the suite names what does",
         "--sabotage", (rule, old, new, (other,)), 1, [missed],
         [other, writ]),
        ("a catcher TESTS does not list is refused, and nothing runs",
         "--sabotage", (rule, old, new, ("test_nobody_wrote",)), 1,
         ["SABOTAGE CATCHER NOT IN TESTS: %s: test_nobody_wrote" % rule], []),
        ("a patch that does not apply is refused, and nothing runs",
         "--sabotage", (rule, "a line the shim has not got\n", new, (writ,)),
         1, ["SABOTAGE PATCH DOES NOT APPLY: %s" % rule], []),
        ("a patch of several parts reverts every part, and is proven as one",
         "--sabotage", (rule, (whole_line, old), (whole_line, new), (writ,)),
         0, [proven], [writ]),
        ("a patch of several parts is refused when one part does not apply",
         "--sabotage",
         (rule, (old, "a line the shim has not got\n"), (new, new), (writ,)),
         1, ["SABOTAGE PATCH DOES NOT APPLY: %s" % rule], []),
        ("a rule that nothing catches is UNPROVEN",
         "--sabotage", (rule, old, old, (writ,)), 1,
         ["UNPROVEN %s: the suite still passes with the rule reverted"
          % rule], [writ, other]),
        ("the audit runs every test, lists what fails, and names a catcher "
         "that passed",
         "--sabotage-all", (rule, old, new, (writ, other)), 0,
         ["proven  %-58s (1 test(s) fail: %s)" % (rule, writ),
          "        named but passing: %s" % other], [writ, other]),
        ("the audit judges by the named catchers too",
         "--sabotage-all", (rule, old, new, (other,)), 1, [missed],
         [writ, other]),
    ]
    bad = 0
    for what, flag, entry, status, verdicts, after in cases:
        del ran[:]
        out = io.StringIO()
        wrong = []
        try:
            with contextlib.redirect_stdout(out):
                got = main([flag], sabotages=[entry], tests=tests)
        except Exception:  # noqa: BLE001 - a harness that raises has failed
            got = None
            wrong.append("raised:\n" + traceback.format_exc())
        if got != status:
            wrong.append("exit %s, not %d" % (got, status))
        for verdict in verdicts:
            if verdict not in out.getvalue().splitlines():
                wrong.append("no line %r" % verdict)
        if ran != base + after:
            wrong.append("ran %r against the rule, not %r"
                         % (ran[len(base):], after))
        print("%s %s" % ("FAIL" if wrong else "ok  ", what))
        if wrong:
            bad += 1
            for w in wrong:
                print("       " + w)
            print("       its output:\n" + out.getvalue())
    if bad:
        print("shim-ownership selftest: %d of %d case(s) failed"
              % (bad, len(cases)))
        return 1
    print("shim-ownership selftest: %d cases OK" % len(cases))
    return 0


def main(argv, sabotages=None, tests=None):
    if "--selftest" in argv:
        return selftest()
    sabotages = SABOTAGES if sabotages is None else sabotages
    tests = TESTS if tests is None else tests
    source = shim_source()
    print("shim-ownership: %d lines of shim read from %s"
          % (len(source.splitlines()), os.path.relpath(SHIM, os.getcwd())))
    failures = run_suite(source, tests=tests)
    if failures:
        print("shim-ownership: %d test(s) failed" % len(failures))
        return 1
    whole = "--sabotage-all" in argv
    if whole or "--sabotage" in argv:
        print("--- sabotage%s ---"
              % (": every test against every rule" if whole else ""))
        unproven = run_sabotages(source, whole, sabotages, tests)
        if unproven:
            print("shim-ownership: %d guard(s) unproven" % len(unproven))
            return 1
        print("shim-ownership: %d tests OK, %d guards sabotage-proven"
              % (len(tests), len(sabotages)))
        return 0
    print("shim-ownership: %d tests OK" % len(tests))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
