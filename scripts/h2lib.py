#!/usr/bin/env python3
"""An HTTP/2 client for the gates that need one (SPEC A18, A43, A44, C7).

The framing is the `h2` package's, so nothing of the server's is trusted to
test itself: its HPACK, its flow control and its stream states are another
project's. What is here is the socket, what each stream has been sent, and
the two rules of that package a check has to step past.

    from h2lib import Client

    c = Client(port)
    r = c.one("/echo", "POST", body=b"octets")
    r.status, r.fields("x-length"), bytes(r.body)

A `Client(window=N)` grants each stream N octets and no more until the check
says so; `cert` speaks TLS, and insists that the server chose `h2`.
"""

import socket
import ssl

import h2.config
import h2.connection
import h2.errors
import h2.events
import h2.settings

# The package takes a GOAWAY as the end of everything and refuses the answers
# behind it. RFC 9113 6.8 has the streams before the last one finish.
_open = h2.connection.ConnectionState.CLIENT_OPEN
h2.connection.H2ConnectionStateMachine._transitions[
    (_open, h2.connection.ConnectionInputs.RECV_GOAWAY)
] = (None, _open)

HOST = "127.0.0.1"


def tls_context(cert, protocols=("h2", "http/1.1")):
    context = ssl.create_default_context(cafile=cert)
    context.set_alpn_protocols(list(protocols))
    return context


def connect(port, cert=None, timeout=5):
    s = socket.create_connection((HOST, port), timeout=timeout)
    # Else a client's own second small write waits 40 ms for an ACK, on Linux.
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    if cert:
        s = tls_context(cert).wrap_socket(s, server_hostname="localhost")
        assert s.selected_alpn_protocol() == "h2", s.selected_alpn_protocol()
    return s


class Answer:
    """What one stream has been sent."""

    def __init__(self):
        self.head = None
        self.body = bytearray()
        self.ended = False
        self.reset = None

    @property
    def status(self):
        return self.fields(":status")[0] if self.head else None

    def fields(self, name):
        return [v for n, v in self.head or () if n == name]

    @property
    def over(self):
        return self.ended or self.reset is not None

    def __repr__(self):
        return "<%s, %d octets, ended %s, reset %s>" % (
            self.status, len(self.body), self.ended, self.reset)


class Client:
    def __init__(self, port, cert=None, window=None, sock=None):
        self.s = sock or connect(port, cert)
        self.scheme = "https" if cert else "http"
        self.c = h2.connection.H2Connection(
            h2.config.H2Configuration(header_encoding="utf-8"))
        self.hold = window is not None
        if self.hold:
            self.c.local_settings = h2.settings.Settings(client=True, initial_values={
                h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: window})
        self.c.decoder.max_header_list_size = 1 << 20
        self.c.initiate_connection()
        self.got = {}
        self.over = None  # "closed", or the code of a GOAWAY
        self.interim = []
        self.mute = False
        self.push()

    def push(self):
        data = self.c.data_to_send()
        if data and not self.mute:
            self.s.sendall(data)

    def shut(self):
        """Send no more: what this client's framing still wants to say goes
        nowhere."""
        # Not `SSLSocket.shutdown`, which forgets the session: what came after
        # would be read as it is on the wire.
        socket.socket.shutdown(self.s, socket.SHUT_WR)
        self.mute = True

    def grant(self, n, stream=None):
        self.c.increment_flow_control_window(n, stream)
        self.push()

    def ask(self, path, method="GET", body=None, extra=(), end=True):
        """A request's stream, its answer collected in `got` from here on."""
        i = self.c.get_next_available_stream_id()
        self.c.send_headers(i, [
            (":method", method), (":scheme", self.scheme),
            (":authority", "t.example"), (":path", path), *extra,
        ], end_stream=end and body is None)
        self.got[i] = Answer()
        self.push()
        if body is not None:
            self.send(i, body, end)
        return i

    def send(self, i, body, end=True):
        """Send as the windows allow. False once the server has answered or
        reset the stream, which takes no more."""
        at = 0
        while at < len(body):
            if self.got[i].over:
                return False
            room = min(self.c.local_flow_control_window(i), 16384, len(body) - at)
            if room <= 0:
                if not self.read():
                    raise AssertionError("closed with a body half sent")
                continue
            self.c.send_data(i, body[at:at + room])
            at += room
            self.push()
        if end:
            self.c.end_stream(i)
            self.push()
        return True

    def cancel(self, i):
        self.c.reset_stream(i, h2.errors.ErrorCodes.CANCEL)
        self.push()

    def read(self):
        """Take what the socket has. False at its end."""
        data = self.s.recv(65536)
        if not data:
            self.over = "closed" if self.over is None else self.over
            return False
        for e in self.c.receive_data(data):
            r = self.got.get(getattr(e, "stream_id", None))
            if isinstance(e, h2.events.ResponseReceived):
                r.head = e.headers
            elif isinstance(e, h2.events.InformationalResponseReceived):
                self.interim.append(e.stream_id)
            elif isinstance(e, h2.events.DataReceived):
                r.body += e.data
                if not self.hold:
                    self.c.acknowledge_received_data(e.flow_controlled_length, e.stream_id)
            elif isinstance(e, h2.events.StreamEnded):
                r.ended = True
            elif isinstance(e, h2.events.StreamReset):
                r.reset = e.error_code
            elif isinstance(e, h2.events.ConnectionTerminated):
                self.over = e.error_code
        self.push()
        return True

    def wait(self, *ids):
        while not all(self.got[i].over for i in ids) and self.read():
            pass
        return [self.got[i] for i in ids]

    def one(self, *a, **k):
        return self.wait(self.ask(*a, **k))[0]

    def close(self):
        self.s.close()
