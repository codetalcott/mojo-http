#!/usr/bin/env python3
"""Break each rule behind SPEC H1-H8 and H10-H13, and insist the gate citing it fails.

TLS fails quietly in both directions: a server that skips close_notify,
loses resumption across workers or tells an application `http` still
serves every request a browser makes, and the user sees nothing until a
client is strict, a reconnect is slow, or a CSRF check refuses a form. So
every rule here is broken on purpose and must be caught by the gate the
SPEC row names: `smoke-tls`, `smoke-tls-gateway`, `smoke-doctor`,
`smoke-host-tls`, `smoke-host-doctor`, `test_tls.mojo`,
`test_tls_tickets.mojo`, `test_host_flags.mojo` or `test_config.mojo`.

A smoke arm rebuilds what its edit reaches first -- `build-wsgi` when it
edits `packages/m0-wsgi/src`, then `build-serve`; the fork resolves from
source, so a fork edit needs `build-serve` alone -- so this takes tens of
minutes and is a pre-release check, beside the other rebuilding harnesses.
A sabotage that does not build is a miss, never a catch, and the tree and
the binary are put back on the way out (`sabotage_lib.py`).

    python3 scripts/tls_sabotage.py
    python3 scripts/tls_sabotage.py --only "close_notify"
    python3 scripts/tls_sabotage.py --skip smoke-tls-gateway
"""

from __future__ import annotations

import sys
from pathlib import Path

from sabotage_lib import (DIAGNOSTIC, POE, Command, Gate, MojoRun, Outcome, last_line,
                          rule, run, run_command)

TLS = Path("packages/m0-http/m0_server/loop/tls.mojo")
RESPONSE = Path("packages/m0-http/m0_server/loop/response.mojo")
REQUEST = Path("packages/m0-http/m0_server/loop/request.mojo")
EVENT_LOOP = Path("packages/m0-http/m0_server/event_loop.mojo")
HOST = Path("packages/m0-http/m0_host/host.mojo")
FLAGS = Path("packages/m0-http/m0_host/flags.mojo")
CONFIG = Path("packages/m0-http/src/config.mojo")
OPENSSL = Path("packages/m0-http/m0_server/c/openssl.mojo")
CONTEXT = Path("packages/m0-http/m0_server/tls_context.mojo")
TICKETS = Path("packages/m0-http/m0_server/tls_tickets.mojo")
M0SERVE = Path("packages/m0-wsgi/m0serve.mojo")
CHECKS = Path("packages/m0-wsgi/src/checks.mojo")
BRIDGE = Path("packages/m0-wsgi/src/bridge.mojo")
HANDLER = Path("packages/m0-wsgi/src/handler.mojo")
EXECUTOR = Path("packages/m0-wsgi/src/asgi_executor.mojo")
SHIM = Path("packages/m0-wsgi/src/shim_source.mojo")

WSGI_SRC = ("packages", "m0-wsgi", "src")

UNIT = "test_tls"
SMOKE = "smoke-tls"
GATEWAY = "smoke-tls-gateway"
DOCTOR = "smoke-doctor"
HOST_UNIT = "test_host_flags"
HOST_DOCTOR = "smoke-host-doctor"
HOST_SMOKE = "smoke-host-tls"
CONFIG_UNIT = "test_config"
TICKETS_UNIT = "test_tls_tickets"

# A context of its own for whoever calls it, from this process's own command
# line: what the host did not do, and would look right doing until a client
# reconnected to another loop.
OWN_TLS = """\
def _own_tls(config: ServerConfig) -> ServerConfig:
    var own = config.copy()
    own.tls = load_host_tls(read_flags_or_exit(AppConfig()).config).context
    return own^


"""

# The record in memory of this process's own, which a fork copies.
PRIVATE_PAGE = (
    ("from std.memory import Pointer\n",
     "unsafe_from_address=map_shared_anonymous(size_of[TicketKeys]()))"),
    ("from std.memory import Pointer\nfrom std.memory.alloc import unsafe_alloc\n",
     "unsafe_from_address=Int(unsafe_alloc[TicketKeys](count=1)))"),
)

RULES = [
    # H6: plain HTTP on the TLS port is answered in plain HTTP.
    rule("the plain request's 400", TLS,
         "                self._answer_plain(slot)\n            self.lib.value().clear_errors()",
         "                pass\n            self.lib.value().clear_errors()",
         gate=UNIT, expect="test_a_plain_request_on_a_tls_port_is_answered_in_plain_http"),
    # H1: a close the server makes sends close_notify.
    rule("close_notify on the server's close", TLS,
         "        _ = lib.shutdown(ssl)\n        lib.free(ssl)",
         "        lib.free(ssl)",
         gate=SMOKE, expect="closed with a bare FIN"),
    # H1: plaintext OpenSSL holds past a read is owed a read.
    rule("the owed read", TLS,
         "        if self.lib.value().has_pending(ssl):\n            self._owe(slot)\n"
         "        else:\n            self.more[slot] = False\n        return UInt(got)",
         "        self.more[slot] = False\n        return UInt(got)",
         gate=SMOKE, expect="sent in one TLS record was not answered"),
    # H1: a static file leaves `sendfile` for the TLS write.
    rule("a static file through the SSL", RESPONSE,
         "    if tls.ssl[slot] != 0:\n        return _pump_body_fd_tls(tls, slot, provision)\n",
         "",
         gate=SMOKE),
    # H1: a FIN without close_notify reads as the peer's end (A12).
    rule("a bare FIN read as the end", OPENSSL,
         "            _SSL_OP_NO_RENEGOTIATION | _SSL_OP_IGNORE_UNEXPECTED_EOF\n",
         "            _SSL_OP_NO_RENEGOTIATION\n",
         gate=SMOKE, expect="a half-closed request"),
    # H7: the floor, the suites, the server's order.
    rule("the TLS 1.2 floor", OPENSSL,
         "        _ = self._ctx_ctrl(ctx, c_int(_SSL_CTRL_SET_MIN_PROTO_VERSION), _TLS1_2_VERSION, 0)\n",
         "",
         gate=SMOKE, expect="was not refused with protocol_version"),
    rule("the TLS 1.2 suites", OPENSSL,
         "        var suites_ok = self._ctx_set_cipher_list(ctx, Int(suites.unsafe_ptr()))",
         "        var suites_ok = 1",
         gate=SMOKE, expect="which the server's list leaves out"),
    rule("the server's order", OPENSSL,
         "            | _SSL_OP_SERVER_PREFERENCE\n        )",
         "        )",
         gate=SMOKE, expect="the client's order won"),
    # H12: a client's renegotiation is refused by the server's own option,
    # which the smoke's configuration leaves alone in refusing it.
    rule("a client's renegotiation refused", OPENSSL,
         "            _SSL_OP_NO_RENEGOTIATION | _SSL_OP_IGNORE_UNEXPECTED_EOF\n",
         "            _SSL_OP_IGNORE_UNEXPECTED_EOF\n",
         gate=SMOKE, expect="the server renegotiated"),
    # H4: what the loader refuses, in its own words.
    rule("an expired certificate refused", OPENSSL,
         "        if self._cmp_now(self._not_after(x509)) == -1:",
         "        if False:",
         gate=UNIT, expect="test_an_expired_certificate_is_refused_with_its_date"),
    rule("a certificate not yet valid refused", OPENSSL,
         "        if self._cmp_now(self._not_before(x509)) == 1:",
         "        if False:",
         gate=UNIT, expect="test_a_certificate_not_yet_valid_is_refused_with_its_date"),
    rule("a key that is not the certificate's named", OPENSSL,
         "self.first_error_is(ERR_LIB_X509, X509_R_KEY_VALUES_MISMATCH)",
         "False",
         gate=UNIT, expect="test_a_key_that_is_not_the_certificates_is_refused"),
    rule("an encrypted key named", OPENSSL,
         "            if encrypted:\n",
         "            if False:\n",
         gate=UNIT, expect="test_an_encrypted_key_is_refused_without_asking_for_its_passphrase"),
    rule("a key too small for the security level named", OPENSSL,
         "self.first_error_is(ERR_LIB_SSL, SSL_R_EE_KEY_TOO_SMALL)",
         "False",
         gate=UNIT, expect="test_a_key_too_small_for_the_security_level_is_refused_naming_it"),
    rule("the security level's sizes", OPENSSL,
         "        rsa = 2048\n",
         "        rsa = 1024\n",
         gate=UNIT, expect="test_each_security_level_names_the_key_it_needs"),
    rule("the key-size refusal through the doctor", OPENSSL,
         "                \" OpenSSL's security level \" + security_level_needs(level)\n",
         "                \" OpenSSL's level \" + security_level_needs(level)\n",
         gate=DOCTOR, expect="the key-size refusal does not name the level"),
    rule("a CA's key too small named", OPENSSL,
         "self.first_error_is(ERR_LIB_SSL, SSL_R_CA_KEY_TOO_SMALL)",
         "False",
         gate=UNIT, expect="test_a_ca_key_too_small_in_the_chain_is_refused_naming_it"),
    rule("the CA's key-size refusal through the doctor", OPENSSL,
         "                \" this OpenSSL's security level \" + security_level_needs(level)\n",
         "                \" this OpenSSL's level \" + security_level_needs(level)\n",
         gate=DOCTOR, expect="the CA's key-size refusal does not say whose key"),
    # The test that puts the error in the queue itself: the library here may
    # be one that never raises it.
    rule("a digest too weak named", OPENSSL,
         "self.first_error_is(ERR_LIB_SSL, SSL_R_CA_MD_TOO_WEAK)",
         "False",
         gate=UNIT, expect="test_the_digest_refusal_is_named_on_every_openssl"),
    rule("whose digest is too weak", OPENSSL,
         "            if self._ctx_get_cert(ctx) != 0:\n",
         "            if False:\n",
         gate=UNIT, expect="test_the_digest_refusal_is_named_on_every_openssl"),
    rule("the security level's digests", OPENSSL,
         "        digest = \"SHA-256\"\n",
         "        digest = \"SHA-224\"\n",
         gate=UNIT, expect="test_each_security_level_names_the_digest_it_needs"),
    # OpenSSL's own answer to the passphrase, which waits at a terminal: the
    # doctor's arm that runs the server on one, not the unit test, which
    # runs on none in CI and would wait on one here.
    rule("an encrypted key's passphrase never asked at the terminal", OPENSSL,
         "        self._ctx_set_passphrase_cb(ctx, _no_passphrase)\n",
         "",
         gate=DOCTOR, expect="still waiting at the terminal"),
    # H4: the refusal list and the doctor.
    rule("the certificate's refusal", CHECKS,
         "        elif facts.tls_error.byte_length() > 0:",
         "        elif False:",
         gate=DOCTOR, expect="an expired certificate: server exits 0, want 78"),
    rule("one half of the pair refused", CHECKS,
         "        if half.byte_length() > 0:",
         "        if False:",
         gate=DOCTOR, expect="a certificate without its key: server exits 78, want 2"),
    # H5: one context, before the fork; the knob.
    rule("the context built after the fork", M0SERVE,
         "    bind_accept_share(share, worker, shared_id_addr())\n",
         "    bind_accept_share(share, worker, shared_id_addr())\n"
         "    if opts.tls.on():\n"
         "        opts.tls = load_tls(opts.tls_cert, opts.tls_key, tls_resume_from_env()).context\n",
         gate=SMOKE, expect="did not resume on worker"),
    rule("M0_TLS_RESUME=0 issues no tickets", CONTEXT,
         '    return getenv("M0_TLS_RESUME", "") != "0"',
         "    return True",
         gate=SMOKE, expect="resumed with tickets off"),
    # H8: the scheme each application sees.
    rule("the scheme the bridge reports", BRIDGE,
         'var scheme = String("https") if secure else String("http")',
         'var scheme = String("http")',
         gate=GATEWAY),
    rule("the unmounted application's scheme", HANDLER,
         "                lifespan=lifespan,\n                secure=opts.tls.on(),\n",
         "                lifespan=lifespan,\n",
         gate=SMOKE, expect="wsgi.url_scheme is"),
    rule("the first mount's scheme", HANDLER,
         "            script_name=opts.mount_prefixes[head],\n            secure=opts.tls.on(),\n",
         "            script_name=opts.mount_prefixes[head],\n",
         gate=GATEWAY, expect="the application mounted at"),
    rule("every other mount's scheme", HANDLER,
         "                    script_name=opts.mount_prefixes[i],\n"
         "                    secure=opts.tls.on(),\n",
         "                    script_name=opts.mount_prefixes[i],\n",
         gate=GATEWAY, expect="the application mounted at"),
    rule("the ASGI executor's scheme", EXECUTOR,
         "            secure=opts[].tls.on(),\n",
         "",
         gate=GATEWAY, expect="the ASGI scope's scheme is"),
    rule("the inverted executor's scheme", EXECUTOR,
         "                secure=opts.tls.on(),\n",
         "",
         gate=GATEWAY, expect="the ASGI scope's scheme is"),
    rule("a WebSocket's wss", SHIM,
         "'scheme': 'wss' if _scope_base['scheme'] == 'https' else 'ws',",
         "'scheme': 'ws',",
         gate=GATEWAY, expect="the ASGI WebSocket scope's scheme"),
    # H1: the error queue is the thread's, shared with any other caller of
    # the same libssl; a read starts with it cleared.
    rule("the error queue cleared before a read", TLS,
         "        self.lib.value().clear_errors()\n        var got = 0\n",
         "        var got = 0\n",
         gate=UNIT, expect="test_an_error_another_caller_left_does_not_hide_the_peers_end"),
    # H1: a slot owed, closed and reused in one pass is not read for its
    # successor.
    rule("a reused slot dropped from the owed list", TLS,
         "            if self.more[s] and self.ssl[s] != 0:\n                out.append(s)\n",
         "            out.append(s)\n",
         gate=UNIT, expect="test_a_slot_owed_then_reused_is_not_read_for_its_successor"),
    # H3: an OpenSSL older than 3.0 is refused by name.
    rule("the 3.0 floor", OPENSSL,
         "    if have < OPENSSL_MIN_VERSION:\n        raise Error(",
         "    if have < 0:\n        raise Error(",
         gate=UNIT, expect="test_an_openssl_below_the_floor_is_refused_by_name"),
    # H13: Homebrew's OpenSSL 4 is searched on macOS, after every OpenSSL 3.
    rule("Homebrew's OpenSSL 4 searched", OPENSSL,
         '        out.append("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib")\n',
         "",
         gate=UNIT, only_on="Darwin",
         expect="test_the_search_path_takes_openssl_3_before_4"),
    rule("OpenSSL 3 searched ahead of 4", OPENSSL,
         '        out.append("/opt/local/lib/libssl.3.dylib")\n'
         '        out.append("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib")\n',
         '        out.append("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib")\n'
         '        out.append("/opt/local/lib/libssl.3.dylib")\n',
         gate=UNIT, only_on="Darwin",
         expect="test_the_search_path_takes_openssl_3_before_4"),
    # H13: an absent library's refusal says what to install.
    rule("the refusal says what to install", OPENSSL,
         '"OpenSSL could not be opened. Install " + _install_hint()\n',
         '"OpenSSL could not be opened. Install one"\n',
         gate=UNIT, expect="test_absent_paths_are_each_named"),
    # H1: the lingering close after a 413 sends close_notify first.
    rule("close_notify ahead of the linger's half-close", REQUEST,
         "        st.tls.close_notify(slot)\n",
         "",
         gate=SMOKE, expect="a bare FIN after a 413"),
    # H1: a read owed after an inverted executor's response is taken now.
    rule("a pass after the inverted completions", EXECUTOR,
         "        if loop.tls.owes_reads():\n            _ = self._pass_with[B]()\n",
         "",
         gate=GATEWAY, expect="a read waited for a tick"),
    # H1: the inverted driver's pass comes back for owed reads itself.
    rule("owed reads taken inside one inverted pass", EVENT_LOOP,
         "        elif st.tls.owes_reads() and owed_reads > 0:\n            owed_reads -= 1\n",
         "",
         gate=GATEWAY, expect="a read waited for a tick"),
    # H4, H10: what the Mojo host refuses, and that it names it.
    rule("the host refuses half a pair (unit)", HOST,
         '    if half.byte_length() > 0:\n        out.append(HostCheck("tls", half, TLS_PAIR_FIX))\n    elif not',
         "    if not",
         gate=HOST_UNIT, expect="test_half_a_tls_pair_is_refused_naming_the_half_given"),
    rule("the host refuses half a pair (doctor)", HOST,
         '    if half.byte_length() > 0:\n        out.append(HostCheck("tls", half, TLS_PAIR_FIX))\n    elif not',
         "    if not",
         gate=HOST_DOCTOR, expect="--tls-cert alone: both exited 0, want 78"),
    rule("the host says why a pair did not load", HOST,
         "    elif not tls.ok():\n        out.append(HostCheck(\"tls\", tls.error, TLS_LOAD_FIX))\n",
         "",
         gate=HOST_DOCTOR, expect="an expired certificate: the refusal does not say"),
    rule("the host refuses a pair nobody loaded", HOST,
         "    elif not tls.context.on():\n",
         "    elif False:\n",
         gate=HOST_UNIT, expect="test_the_tls_check_says_what_loading_the_pair_found"),
    # H10: the context the host loaded is the one it serves, and says so.
    rule("the host serves the context it loaded", HOST,
         "    server_config.tls = tls.context\n",
         "",
         gate=HOST_DOCTOR, expect="a request over TLS failed"),
    rule("the host's listening line says https", HOST,
         "    var workers = config.workers\n\n    var listener = ListenConfig(secure=server_config.tls.on())",
         "    var workers = config.workers\n\n    var listener = ListenConfig()",
         gate=HOST_DOCTOR, expect="listening on https://"),
    rule("the application's own context stands", HOST,
         "    var tls = load_host_tls(config, server_config.tls)\n",
         "    var tls = load_host_tls(config)\n",
         gate=HOST_DOCTOR, expect="the application's own TLS context: serving on port"),
    rule("the pair alone does not make the base URL https", CONFIG,
         '            "https" if secure else "http", "://localhost:", self.port\n',
         '            "https" if self.tls_given() else "http", "://localhost:", self.port\n',
         gate=CONFIG_UNIT, expect="test_the_tls_pair_is_two_paths_and_leaves_the_base_url_alone"),
    rule("the host that serves the pair makes it https", FLAGS,
         "        flags.config.resolve_base_url(secure=True)\n",
         "        pass\n",
         gate=HOST_UNIT, expect="test_the_tls_flags_outrank_their_variables_and_move_the_base_url"),
    rule("the host's base URL is moved only from the default", FLAGS,
         "    if flags.config.tls_given() and flags.config.base_url == plain:\n",
         "    if flags.config.tls_given():\n",
         gate=HOST_UNIT, expect="test_the_tls_flags_outrank_their_variables_and_move_the_base_url"),
    # H5 on the host: one context for every loop, on a thread or forked.
    rule("the host's loops on threads share one context", HOST,
         ("def _run_loop[H: AppHandler](\n", "        backend,\n        config,\n        address,\n"),
         (OWN_TLS + "def _run_loop[H: AppHandler](\n",
          "        backend,\n        _own_tls(config),\n        address,\n"),
         gate=HOST_SMOKE, expect="did not resume on worker"),
    rule("the host's forked workers share one context", HOST,
         "    var shutdown_fd = install_shutdown_signals()\n    if forked and shutdown_fd >= 0:\n",
         "    var shutdown_fd = install_shutdown_signals()\n"
         "    server_config.tls = load_host_tls(config).context\n"
         "    if forked and shutdown_fd >= 0:\n",
         gate=HOST_SMOKE, expect="did not resume on worker"),
    # H11: the ticket key turns over, for every process at once.
    rule("tickets sealed under the keys that turn over", CONTEXT,
         "        if resume:\n            install_ticket_keys(lib, ctx, ticket_epoch_from_env())\n",
         "",
         gate=SMOKE, expect="its key outlived two epochs"),
    rule("the last epoch's key opens its tickets", TICKETS,
         "        elif keys[].has_previous and _same(",
         "        elif False and _same(",
         gate=SMOKE, expect="did not resume under an epoch of"),
    rule("the last epoch's key opens its tickets (loops)", TICKETS,
         "        elif keys[].has_previous and _same(",
         "        elif False and _same(",
         gate=HOST_SMOKE, expect="did not resume under an epoch of"),
    rule("one record for every worker", TICKETS, PRIVATE_PAGE[0], PRIVATE_PAGE[1],
         gate=SMOKE, expect="did not resume under an epoch of"),
    rule("one record for the supervisor too", TICKETS, PRIVATE_PAGE[0], PRIVATE_PAGE[1],
         gate=TICKETS_UNIT, expect="test_a_forked_workers_turn_is_the_supervisors_too"),
    rule("no key before the first epoch's", TICKETS,
         "        k.has_previous = k.epoch >= 0 and due == k.epoch + 1\n",
         "        k.has_previous = due == k.epoch + 1\n",
         gate=TICKETS_UNIT, expect="test_a_name_nobody_gave_opens_nothing"),
    rule("a key two epochs old opens nothing after one turn", TICKETS,
         "        k.has_previous = k.epoch >= 0 and due == k.epoch + 1\n",
         "        k.has_previous = k.epoch >= 0\n",
         gate=TICKETS_UNIT, expect="test_an_epoch_nobody_connected_in_ends_the_key_before_it"),
    rule("all of the key drawn, not its head", TICKETS,
         "    var ok = lib.random(fresh, TICKET_KEY_SIZE)\n",
         "    var ok = lib.random(fresh, MAC_KEY_SIZE)\n",
         gate=TICKETS_UNIT, expect="the AES key did not turn over"),
    rule("one loop at a time on the record", TICKETS,
         "        if word[].compare_exchange(holder, Int64(now)):\n            return now\n        # `holder`",
         "        if True:\n            return now\n        # `holder`",
         gate=TICKETS_UNIT, expect="keys taken half turned"),
    rule("a held lock is not waited out", TICKETS,
         "comptime _WAIT_NS = 2_000_000\n",
         "comptime _WAIT_NS = 3_000_000_000\n",
         gate=TICKETS_UNIT, expect="a held lock was waited out"),
    rule("a dead holder's lock is taken", TICKETS,
         "        if holder != 0 and now - Int(holder) >= _ABANDONED_NS:\n",
         "        if False:\n",
         gate=TICKETS_UNIT,
         expect="test_a_lock_its_holder_died_with_is_taken_and_the_keys_drawn_again"),
    rule("an overtaken holder leaves the lock alone", TICKETS,
         "    _ = _held_since(keys)[].compare_exchange(mine, Int64(0))\n",
         "    _held_since(keys)[].store(0)\n",
         gate=TICKETS_UNIT,
         expect="test_a_holder_whose_lock_was_taken_does_not_release_the_taker"),
    rule("the knob only shortens the epoch", TICKETS,
         "        return s if 0 < s <= TICKET_EPOCH_S else TICKET_EPOCH_S\n",
         "        return s if 0 < s else TICKET_EPOCH_S\n",
         gate=TICKETS_UNIT, expect="test_the_epoch_is_twelve_hours_and_the_knob_only_shortens_it"),
    rule("a ticket of the last epoch is replaced", TICKETS,
         "            found = 2\n",
         "            found = 1\n",
         gate=HOST_SMOKE, expect="TLS 1.2 tickets were replaced"),
    rule("a resumed TLS 1.3 client is given its next ticket", TICKETS,
         "        if answer == 1 and lib.is_tls13(ssl):\n            answer = 2\n",
         "",
         gate=SMOKE, expect="0 of 39 resumed connections were given a next ticket"),
    rule("a dead holder's keys are drawn again", TICKETS,
         "                keys[].has_previous = False\n                keys[].epoch = -1\n",
         "",
         gate=TICKETS_UNIT,
         expect="test_a_lock_its_holder_died_with_is_taken_and_the_keys_drawn_again"),
]


_wsgi_sabotaged = False  # `m0_wsgi.mojoc` was last built from an edited tree


def build(paths) -> Outcome | None:
    """Rebuild what the edited files reach; None once it built.

    `build-serve` compiles `m0serve.mojo` against `m0_wsgi.mojoc`, so an
    edit to `packages/m0-wsgi/src` needs `build-wsgi` first or the binary
    holds the unsabotaged package and the rule looks guarded when nothing
    was tested. The build after that one needs it as well, whatever it
    edits: the package still holds the last rule's sabotage, and a gate can
    fail on that. The fork resolves from source in `build-serve`."""
    global _wsgi_sabotaged
    edits_wsgi = any(Path(p).parts[:3] == WSGI_SRC for p in paths)
    tasks = ["build-serve"]
    if edits_wsgi or _wsgi_sabotaged:
        tasks.insert(0, "build-wsgi")
    _wsgi_sabotaged = _wsgi_sabotaged or edits_wsgi
    for task in tasks:
        p = run_command([POE, task], timeout=1800)
        if p.timed_out:
            return Outcome.unbuilt(f"`poe {task}` timed out", p.output)
        if p.returncode != 0:
            said = DIAGNOSTIC.search(p.output)
            return Outcome.unbuilt(
                f"`poe {task}`: " + (said.group(0).strip() if said else last_line(p.output)),
                p.output)
    _wsgi_sabotaged = edits_wsgi
    return None


class Smoke(Gate):
    """Build, then the smoke, judged by its own pass line."""

    def __init__(self, task: str, passes: str = ""):
        self.smoke = Command([POE, task], passes=passes or f"{task} OK", timeout=900)

    def run(self, texts) -> Outcome:
        return build(texts) or self.smoke.run(texts)


GATES = {
    UNIT: MojoRun("packages/m0-http/test/test_tls.mojo"),
    SMOKE: Smoke(SMOKE),
    GATEWAY: Smoke(GATEWAY),
    DOCTOR: Smoke(DOCTOR, "--doctor agrees with the server on every refusal"),
    HOST_UNIT: MojoRun("packages/m0-http/test/test_host_flags.mojo"),
    # The host builds its own gate app from source: nothing to rebuild.
    HOST_DOCTOR: Command([POE, HOST_DOCTOR], passes="smoke-host-doctor OK", timeout=900),
    HOST_SMOKE: Command([POE, HOST_SMOKE], passes="smoke-host-tls OK", timeout=900),
    CONFIG_UNIT: MojoRun("packages/m0-http/test/test_config.mojo"),
    TICKETS_UNIT: MojoRun("packages/m0-http/test/test_tls_tickets.mojo"),
}


def finish(interrupted: bool) -> bool:
    """Leave `m0_wsgi.mojoc` and `bin/m0serve` built from the restored tree."""
    if interrupted:
        print("m0_wsgi.mojoc and bin/m0serve may still hold a sabotage: run "
              "`uv run poe build-wsgi`, then `build-serve`", flush=True)
        return False
    failed = build([Path(*WSGI_SRC)])
    if failed is not None:
        print(f"rebuilding from the restored tree FAILED: {failed.detail}", flush=True)
        return False
    return True


def main(argv: list[str]) -> int:
    return run("sabotage-tls", RULES, GATES, argv, finish=finish)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
