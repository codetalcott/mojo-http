from m0_server.http import HTTPRequest, HTTPResponse


trait HTTPService:
    """The handler contract. `func` is the only method you must write.

    The other fifteen carry default bodies — the same empty implementations
    every handler used to spell out by hand — so a handler declares only the
    hooks it actually uses. Overriding one is ordinary: define it and yours
    wins.

    That is also what makes the trait extensible. A method added here WITH a
    default no longer breaks every implementer in the repo at once; a method
    added without one still does, so give new hooks a default unless there is
    a reason not to. `test_service.mojo` holds a handler that implements
    `func` alone, and exists to fail compilation if a default is ever
    removed.
    """

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        """Answer a request. The one method with no default."""
        ...

    def before_request(mut self, req: HTTPRequest) -> Optional[HTTPResponse]:
        """Called before func(). Return a response to short-circuit (e.g. CORS preflight, auth).
        Return None to continue to func().
        """
        return None

    def after_response(mut self, req_method: String, req_path: String, mut resp: HTTPResponse):
        """Called after func() with the response. Add headers, log, etc."""
        pass

    def sse_drain_slot(mut self, slot: Int) -> List[UInt8]:
        """Return and clear pending SSE outbound data for a slot."""
        return List[UInt8]()

    def sse_is_streaming(self, slot: Int) -> Bool:
        """Whether a channel stream's producer is still subscribed on `slot`.

        Read at one site, `loop/streams.mojo`'s outbox sweep, and only for a
        channel stream: one an executor, or a pool thread streaming a WSGI
        iterable, feeds through the chunk channel. The sweep asks once per
        pass, after the drain, and False ENDS the stream: a chunked one gets
        its terminator and the connection goes on as its request asked, and
        any other closes, a WebSocket after the close linger. A held or
        native stream is never asked, so the answer for one changes nothing.
        """
        return False

    def sse_slot_disconnected(mut self, slot: Int):
        """`slot`'s stream is over: drop its subscription and forget the slot.

        Called from `_close_slot` (`loop/state.mojo`) for any SSE or
        WebSocket slot, by whatever path closed it, and from
        `_finish_response` (`loop/response.mojo`) for a HEAD that drew a
        streaming response: the handler had already subscribed the slot, and
        the response goes out as an ordinary head with no stream.
        """
        pass

    def sse_peer_frame(mut self, url: String, event_id: Int, frame: List[UInt8]):
        """Deliver one frame the loop drained from a bus channel.

        Called by `_deliver_bus_frames` (`loop/streams.mojo`) for each frame
        on `bus_read_fd` (another worker's broadcast, under a multi-worker
        SSE setup), on `peer_bus_fd`, and on the executor's chunk-stream
        channel. A pool thread's `h`/`H` hold frames arrive the same way,
        with a reserved `\\x01` url naming the slot instead of a channel
        (`send_hold_frame`, `hold.mojo`). Queue the frame for local
        subscribers of `url` — `DatastarStream.deliver_peer` is the standard
        wiring. Non-streaming handlers leave it empty.
        """
        pass

    def tick(mut self, now_ms: Int):
        """Scheduled wakeup from the event loop — the application timer hook.

        Fires every `ServerConfig.app_tick_ms` milliseconds (0, the default,
        means never), with a monotonic timestamp for handlers running their
        own sub-schedules. This is the one place server-initiated work can
        happen: broadcast from here and the same loop pass delivers it, no
        inbound request required.

        Keep it quick — the tick runs on the event loop thread, and every
        connection waits while it does. What costs is the DUTY CYCLE, work
        over period: throughput retention tracks `1 - duty` and the work
        transfers into p99 roughly one for one (measured at 60Hz). Under
        about 5% it is noise; at 25% a fifth of the throughput is gone; at
        50% half is. A rare expensive tick is the shape that hides — it
        leaves p50 and p99 healthy and shows only in the maximum.

        So SCHEDULE from the tick rather than working in it. Periodic work
        with a real budget belongs on a thread of its own, publishing
        through the `BroadcastBus` as `--pg-listen`'s listener does; the
        loop picks it up through `sse_peer_frame` and pays only the drain.
        """
        pass

    def ws_message(mut self, slot: Int, opcode: Int, payload: List[UInt8]):
        """A complete WebSocket message from the client on `slot`.

        Fires only on connections a `func` response upgraded (see
        `websocket_upgrade` in `websocket.mojo`). Fragments arrive already
        assembled; `opcode` is WS_OP_TEXT or WS_OP_BINARY. Control frames
        never reach here — the loop answers ping and close itself. To send,
        queue `encode_ws_frame(...)` bytes for the slot and return them from
        `sse_drain_slot`; the outbox contract (and `sse_slot_disconnected`
        cleanup) is shared between SSE and WebSocket slots. Handlers that
        never upgrade leave this empty.
        """
        pass

    def ws_message_take(mut self, slot: Int, opcode: Int, payload: List[UInt8]) -> Bool:
        """`ws_message`, with a voice: False asks the loop to STOP READING.

        The loop calls THIS hook, not `ws_message` — the default forwards,
        so a handler that wrote only `ws_message` behaves as before. A
        handler that hands messages to another thread over a channel that
        can fill returns False for a message it PARKED rather than
        delivered; the loop then takes the slot off the read set, so the
        socket's receive buffer fills, TCP advertises a zero window, and
        the CLIENT stops sending — flow control end to end, instead of the
        silent drop this hook replaced (2 881 of 3 000 inbound messages
        lost, against a clean server log). False means "parked, and I will
        name this slot in `take_ws_resumes` when it may read again" — never
        "dropped": a parked message is still owed.
        """
        self.ws_message(slot, opcode, payload)
        return True

    def ws_close_code(mut self, slot: Int, code: Int):
        """The code a WebSocket's close carried, just before the loop closes
        `slot` (SPEC L28): the client's own, 1005 for a Close with no code,
        or the one this side sent for a protocol failure. A socket that ends
        any other way -- a reset, an idle or outbox limit -- never calls
        this, which is RFC 6455's 1006. Handlers that tell nobody leave it
        empty.
        """
        pass

    def take_ws_closes(mut self) -> List[Int]:
        """Slots whose WebSocket the handler has closed itself, a Close
        frame already queued in the outbox (SPEC I26).

        Called once per loop pass, at the bottom. The loop treats each named
        socket as it treats one after its OWN Close: `closing`, so the
        peer's reply ends the connection with no second Close, and the
        close linger, so a peer that never replies is let go. A handler that
        never closes a socket itself names none; the default is that
        handler.
        """
        return List[Int]()

    def take_ws_resumes(mut self) -> List[Int]:
        """Slots whose inbound flow may resume — parked messages all sent.

        Called once per loop pass, at the bottom (`loop/streams.mojo`). The
        loop re-arms each named slot's read through `_arm_reads`, which
        leaves a slot still RESPONDING alone: the completion of its send
        arms reads, and arming them here would replace the pending write
        one-shot. A resumed read is level-triggered on kqueue, and epoll
        delivers an edge at ADD time for bytes already buffered, so nothing
        is stranded. A handler that never returns False from
        `ws_message_take` never names a slot; the default is that handler.
        """
        return List[Int]()

    def take_ready_streams(mut self, mut slots: List[Int]) -> Bool:
        """Name the streams that have something for the loop, and say
        whether this handler names them at all.

        Called once per loop pass, before the outbox drain
        (`loop/streams.mojo`). A handler that answers True appends to `slots`
        every slot whose outbox has gained bytes since its last call, and
        every slot whose stream has ended since -- whatever would change
        what `sse_drain_slot` hands out or what `sse_is_streaming` answers
        -- and the loop drains those, with the slots whose last frame has
        just landed, rather than every stream it holds (SPEC C24). A slot
        named twice, or named with nothing left to send, costs one visit.
        A slot it fails to name waits: its bytes go out when something
        else names it, which may be never, so a handler that answers True
        names from every outbox `sse_drain_slot` drains.

        The default names nothing and answers False, and the loop then asks
        `sse_drain_slot` of every stream on every pass: right for any
        handler, at the cost of a visit per held stream per pass, which on
        m0serve was 13% of a loop's requests a second at 1008 idle streams,
        and with 15000 a request's median went from 0.035 ms to 0.37 ms. `SSERegistry`, `DatastarStream`, `WSHub` and
        `Feed` keep the list; a handler forwards their `take_ready`.
        """
        return False

    def peer_finished(mut self, slot: Int, lane: Int):
        """`slot`'s peer shut down its sending side while its request is
        out on `lane`, an asyncio executor's (SPEC L42), or while that
        executor is streaming the answer (A45).

        The connection stays as it is: the request is still owed its answer
        and the completion, or the rest of the stream, goes out, since a
        half-close says "that is the whole request", not "I have gone".
        This only lets a handler tell an application that asked, as an ASGI
        `receive()` does. Called once a request, on the loop, and not for a
        peer that had already finished when its request was handed over,
        nor for an event stream, which closes instead. The default does
        nothing.

        Over HTTP/2 it is also how a peer that has gone is told of: one
        that reset its stream, or whose connection closed, and once more
        where that follows a half-close. Its answer, if there is one, is
        dropped."""
        pass

    def direct_job(mut self, slot: Int) -> Bool:
        """Take a parked request for an executor lane on THIS thread, or decline.

        The loop inversion's submit seam. When the event loop runs as a
        callback inside an asyncio loop — one thread, the executor's — a
        request bound for the executor no longer needs a datagram and a
        wake to reach it: the loop parks the request in the `OffloadPool`
        as it always did, then asks the handler to take it HERE. A handler
        that returns True has started the job (typically by handing the
        parked request to its asyncio loop as a task) and will answer it
        through the pool's completion path; one that returns False gets the
        datagram it always got. The default declines, so every handler that
        is not the inverted executor is unaffected. Only ever called for a
        slot the loop has already marked offloaded and stamped with its lane.
        """
        return False
