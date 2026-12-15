"""Tests for M0_-prefixed environment configuration.

These run in one process and mutate the environment, so every test sets the
variables it cares about *and* clears the rest — otherwise a value set by an
earlier test decides a later one, and the order the runner happens to pick
becomes part of the contract.

The behaviour worth pinning is what happens to bad input. A server reads these
at startup and cannot ask again, so `_parse_int_env` swallows anything
unparseable and returns the default. That is a defensible choice and a
surprising one: `M0_PORT=80eighty` silently serves on 8080 rather than
refusing to start.
"""

from std.os import setenv
from std.testing import assert_equal, assert_true, assert_false, TestSuite

from src.config import AppConfig, listen_host, parse_env_int, threads_conflict
from m0_server.server_config import ServerConfig


def _clear():
    """Empty every M0_ variable. The loader treats empty as unset."""
    for name in [
        String("M0_HOST"),
        String("M0_PORT"),
        String("M0_BASE_URL"),
        String("M0_WORKERS"),
        String("M0_THREADS"),
        String("M0_ACCESS_LOG"),
        String("M0_SSE_HEARTBEAT_MS"),
        String("M0_APP_TICK_MS"),
        String("M0_MAX_KEEPALIVE_REQUESTS"),
        String("M0_MAX_CONNECTIONS"),
        String("M0_TLS_CERT"),
        String("M0_TLS_KEY"),
    ]:
        _ = setenv(name, "", True)


def _with(name: String, value: String) raises -> AppConfig:
    _clear()
    _ = setenv(name, value, True)
    return AppConfig()


def test_defaults_when_nothing_is_set() raises:
    _clear()
    var c = AppConfig()
    assert_equal(c.port, 8080)
    assert_equal(c.workers, 1)
    assert_false(c.access_log)
    assert_equal(c.base_url, "http://localhost:8080")


def test_default_port_argument_is_honoured() raises:
    _clear()
    var c = AppConfig(9999)
    assert_equal(c.port, 9999)
    assert_equal(c.base_url, "http://localhost:9999")


def test_port_is_read_from_the_environment() raises:
    var c = _with("M0_PORT", "3000")
    assert_equal(c.port, 3000)
    assert_equal(c.base_url, "http://localhost:3000")


def test_a_non_numeric_port_falls_back_to_the_default() raises:
    var c = _with("M0_PORT", "80eighty")
    assert_equal(c.port, 8080)


def test_a_negative_port_falls_back_to_the_default() raises:
    """The '-' is not a digit, so this takes the same path as any junk."""
    var c = _with("M0_PORT", "-1")
    assert_equal(c.port, 8080)


def test_a_number_too_large_for_an_int_falls_back_to_the_default() raises:
    """A value whose digits overflow an `Int` is unreadable, as `80eighty`
    is, and falls back to the default (review record LF49).

    The digits were accumulated with no overflow check, so the number
    wrapped: `M0_PORT=18446744073709551696` (2^64 + 80) served on port 80,
    `M0_WORKERS=18446744073709551618` (2^64 + 2) forked two workers, and one
    past the largest `Int` read as the most negative. The largest `Int`
    still reads as itself, leading zeros and all.
    """
    assert_equal(_with("M0_PORT", "18446744073709551696").port, 8080)
    assert_equal(_with("M0_WORKERS", "18446744073709551618").workers, 1)
    assert_equal(_with("M0_PORT", "9223372036854775808").port, 8080)
    assert_equal(_with("M0_PORT", "99999999999999999999999999").port, 8080)
    assert_equal(_with("M0_PORT", "9223372036854775807").port, 9223372036854775807)
    assert_equal(_with("M0_PORT", "0009223372036854775807").port, 9223372036854775807)
    assert_false(Bool(parse_env_int("18446744073709551696")))
    assert_false(Bool(parse_env_int("80eighty")))
    assert_false(Bool(parse_env_int("")))
    assert_equal(parse_env_int("080").value(), 80)


def test_workers_is_read_from_the_environment() raises:
    var c = _with("M0_WORKERS", "4")
    assert_equal(c.workers, 4)


def test_threads_defaults_to_one() raises:
    _clear()
    assert_equal(AppConfig().threads, 1)


def test_threads_is_read_from_the_environment() raises:
    assert_equal(_with("M0_THREADS", "4").threads, 4)


def test_a_non_numeric_threads_falls_back_to_one() raises:
    assert_equal(_with("M0_THREADS", "four").threads, 1)


def test_threads_and_workers_conflict_only_when_both_exceed_one() raises:
    """One of each mode is the default and fine; asking for both is not."""
    assert_true(threads_conflict(2, 2))
    assert_true(threads_conflict(4, 2))
    assert_false(threads_conflict(1, 4))
    assert_false(threads_conflict(4, 1))
    assert_false(threads_conflict(1, 1))
    var msg = threads_conflict(2, 3)
    assert_true(msg.value().find("mutually exclusive") >= 0)
    assert_true(msg.value().find("workers=2") >= 0)
    assert_true(msg.value().find("threads=3") >= 0)


def test_base_url_overrides_the_derived_default() raises:
    var c = _with("M0_BASE_URL", "https://api.example.com")
    assert_equal(c.base_url, "https://api.example.com")


def test_base_url_is_derived_from_the_configured_port() raises:
    _clear()
    _ = setenv("M0_PORT", "1234", True)
    var c = AppConfig()
    assert_equal(c.base_url, "http://localhost:1234")


def test_the_tls_pair_is_two_paths_and_leaves_the_base_url_alone() raises:
    """`M0_TLS_CERT` and `M0_TLS_KEY`, trimmed, read by this loader for both
    entry points. The derived URL stays `http`: a program that gives this
    config to a `Server` of its own serves plain HTTP, pair or no pair, and
    the host, which serves it, says `https` itself.

    covers: H10
    """
    _clear()
    _ = setenv("M0_TLS_CERT", " /srv/cert.pem ", True)
    var half = AppConfig()
    assert_equal(half.tls_cert, "/srv/cert.pem")
    assert_false(half.tls_given())
    _ = setenv("M0_TLS_KEY", "/srv/key.pem", True)
    var whole = AppConfig()
    _clear()
    assert_true(whole.tls_given())
    assert_equal(whole.tls_key, "/srv/key.pem")
    assert_equal(whole.base_url, "http://localhost:8080")
    whole.resolve_base_url(secure=True)
    assert_equal(whole.base_url, "https://localhost:8080")


def test_access_log_accepts_true_and_one() raises:
    assert_true(_with("M0_ACCESS_LOG", "true").access_log)
    assert_true(_with("M0_ACCESS_LOG", "1").access_log)


def test_access_log_is_case_sensitive() raises:
    """Documents a sharp edge: "TRUE" and "yes" both leave logging off."""
    assert_false(_with("M0_ACCESS_LOG", "TRUE").access_log)
    assert_false(_with("M0_ACCESS_LOG", "yes").access_log)
    assert_false(_with("M0_ACCESS_LOG", "0").access_log)


def test_max_keepalive_requests_defaults_and_reaches_the_server_config() raises:
    """The environment's cap is the ServerConfig's cap; 0 means never close
    for count; junk and negatives fall back to the default rather than to
    "never", because a typo must not silently turn the cap off."""
    _clear()
    var c = AppConfig()
    assert_equal(c.max_keepalive_requests, c.server_config().max_keepalive_requests)
    assert_equal(_with("M0_MAX_KEEPALIVE_REQUESTS", "1000").server_config().max_keepalive_requests, 1000)
    assert_equal(_with("M0_MAX_KEEPALIVE_REQUESTS", "0").server_config().max_keepalive_requests, 0)
    assert_equal(_with("M0_MAX_KEEPALIVE_REQUESTS", "-5").max_keepalive_requests, c.max_keepalive_requests)
    assert_equal(_with("M0_MAX_KEEPALIVE_REQUESTS", "lots").max_keepalive_requests, c.max_keepalive_requests)


def test_sse_heartbeat_defaults_to_fifteen_seconds() raises:
    _clear()
    assert_equal(AppConfig().sse_heartbeat_ms, 15000)


def test_sse_heartbeat_is_read_from_the_environment() raises:
    assert_equal(_with("M0_SSE_HEARTBEAT_MS", "500").sse_heartbeat_ms, 500)


def test_sse_heartbeat_zero_disables() raises:
    """0 is a valid value, not junk: it turns heartbeats off entirely."""
    assert_equal(_with("M0_SSE_HEARTBEAT_MS", "0").sse_heartbeat_ms, 0)


def test_app_tick_defaults_to_off() raises:
    """The tick is opt-in: 0 means the hook never fires."""
    _clear()
    assert_equal(AppConfig().app_tick_ms, 0)


def test_app_tick_is_read_from_the_environment() raises:
    assert_equal(_with("M0_APP_TICK_MS", "1000").app_tick_ms, 1000)


def test_address_binds_the_loopback_unless_an_interface_is_named() raises:
    """Unset, the server listens on this machine alone; `M0_HOST=0.0.0.0`
    is every IPv4 interface, what a container sets.

    covers: M31
    """
    var c = _with("M0_PORT", "8081")
    assert_equal(c.host, "127.0.0.1")
    assert_equal(c.address(), "127.0.0.1:8081")
    assert_equal(_with("M0_HOST", "0.0.0.0").address(), "0.0.0.0:8080")


def test_host_is_read_from_the_environment() raises:
    _clear()
    _ = setenv("M0_HOST", "127.0.0.1", True)
    _ = setenv("M0_PORT", "8081", True)
    var c = AppConfig()
    assert_equal(c.host, "127.0.0.1")
    assert_equal(c.address(), "127.0.0.1:8081")
    _clear()


def test_host_localhost_means_loopback() raises:
    """The listener resolves nothing; the one name everyone types is mapped
    by hand to the loopback it has always meant, so it binds rather than
    fails."""
    var c = _with("M0_HOST", "localhost")
    assert_equal(c.host, "127.0.0.1")


def test_an_ipv6_host_is_bracketed_in_the_address() raises:
    """`M0_HOST=::` is an IPv6 listener, and its address is `[::]:8081`:
    `:::8081` is what the listener's parser refuses as too many colons
    (review R15). A host written in brackets, as in a URL, loses them."""
    var c = _with("M0_HOST", "::")
    assert_equal(c.host, "::")
    assert_equal(c.address(), "[::]:8080")
    c = _with("M0_HOST", "[::1]")
    assert_equal(c.host, "::1")
    assert_equal(c.address(), "[::1]:8080")
    assert_equal(listen_host("[::]"), "::")
    assert_equal(listen_host("::1"), "::1")
    assert_equal(listen_host("localhost"), "127.0.0.1")
    assert_equal(listen_host("[::1"), "[::1", "an unmatched bracket is left for the listener to refuse")
    assert_equal(listen_host("0.0.0.0"), "0.0.0.0")


def test_host_is_trimmed_and_otherwise_verbatim() raises:
    assert_equal(_with("M0_HOST", " 10.0.0.5 ").host, "10.0.0.5")
    assert_equal(_with("M0_HOST", "   ").host, "127.0.0.1")


def test_config_is_copyable_and_movable() raises:
    """AppConfig is passed by value into handlers; both paths must hold."""
    _clear()
    _ = setenv("M0_HOST", "127.0.0.1", True)
    _ = setenv("M0_PORT", "4242", True)
    var c = AppConfig()
    var copied = c.copy()
    assert_equal(copied.port, 4242)
    assert_equal(copied.host, "127.0.0.1")
    assert_equal(copied.base_url, "http://localhost:4242")
    var moved = copied^
    assert_equal(moved.port, 4242)
    assert_equal(moved.address(), "127.0.0.1:4242")
    assert_equal(moved.threads, 1)
    _clear()


# --- the AppConfig -> ServerConfig mapping ---------------------------------
#
# Every app used to copy these fields across by hand, each a different subset,
# and two copied none — so M0_ACCESS_LOG silently did nothing in notes_api and
# hello. `server_config()` is the single mapping; these are what stop it
# drifting back.


def test_server_config_carries_every_shared_field() raises:
    _clear()
    _ = setenv("M0_ACCESS_LOG", "1", True)
    _ = setenv("M0_SSE_HEARTBEAT_MS", "700", True)
    _ = setenv("M0_APP_TICK_MS", "250", True)
    var config = AppConfig()
    var sc = config.server_config()
    assert_true(sc.access_log)
    assert_equal(sc.sse_heartbeat_ms, 700)
    assert_equal(sc.app_tick_ms, 250)
    _clear()


def test_server_config_reflects_the_off_settings_too() raises:
    # A mapping that only ever ORs values in would pass the test above while
    # ignoring a deliberate "off".
    _clear()
    _ = setenv("M0_SSE_HEARTBEAT_MS", "0", True)
    var config = AppConfig()
    var sc = config.server_config()
    assert_false(sc.access_log)
    assert_equal(sc.sse_heartbeat_ms, 0)
    assert_equal(sc.app_tick_ms, 0)
    _clear()


def test_server_config_leaves_server_only_tuning_at_defaults() raises:
    # The environment is not allowed to reach body caps or timeouts; those
    # stay wherever ServerConfig() puts them. The connection count is the
    # exception, `M0_MAX_CONNECTIONS`, and unset it is the default too.
    _clear()
    _ = setenv("M0_ACCESS_LOG", "true", True)
    var mapped = AppConfig().server_config()
    var plain = ServerConfig()
    assert_equal(mapped.max_connections, plain.max_connections)
    assert_equal(mapped.max_keepalive_requests, plain.max_keepalive_requests)
    assert_equal(mapped.socket_buffer_size, plain.socket_buffer_size)
    assert_equal(mapped.max_request_body_size, plain.max_request_body_size)
    assert_equal(mapped.header_read_timeout, plain.header_read_timeout)
    assert_equal(mapped.idle_timeout, plain.idle_timeout)
    _clear()


def test_the_connection_count_reaches_the_server_config_when_a_loop_holds_it() raises:
    """`M0_MAX_CONNECTIONS` is the fifth shared field (SPEC E43). It is read
    as written, so the host's `max-connections` check sees 0 or 65537 and
    refuses it with 78; and `server_config` passes on only a count one loop
    can hold, so an application that builds a `Server` from it without the
    host's checks gets the default rather than a loop of no slots.

    covers: E43
    """
    _clear()
    var plain = ServerConfig().max_connections
    _ = setenv("M0_MAX_CONNECTIONS", "2048", True)
    assert_equal(AppConfig().max_connections, 2048)
    assert_equal(AppConfig().server_config().max_connections, 2048)
    _ = setenv("M0_MAX_CONNECTIONS", "65536", True)
    assert_equal(AppConfig().server_config().max_connections, 65536)
    _ = setenv("M0_MAX_CONNECTIONS", "1", True)
    assert_equal(AppConfig().server_config().max_connections, 1)
    _ = setenv("M0_MAX_CONNECTIONS", "0", True)
    assert_equal(AppConfig().max_connections, 0)
    assert_equal(AppConfig().server_config().max_connections, plain)
    _ = setenv("M0_MAX_CONNECTIONS", "65537", True)
    assert_equal(AppConfig().max_connections, 65537)
    assert_equal(AppConfig().server_config().max_connections, plain)
    _ = setenv("M0_MAX_CONNECTIONS", "many", True)
    assert_equal(AppConfig().max_connections, plain)
    _clear()
    assert_equal(AppConfig().max_connections, plain)


def test_recv_buffer_limit_covers_headers_plus_body() raises:
    """A body the server advertises as acceptable must fit its receive buffer.

    `recv_buffer_max` alone was 2 MB against a 4 MB body default, so every
    upload between the two was refused — as a 400 from the buffer check,
    not the 413 the body limit sends. The limit is derived, so raising the
    body cap raises it with it.
    """
    var sc = ServerConfig()
    assert_true(
        sc.recv_buffer_limit() >= sc.max_total_header_size + sc.max_request_body_size,
        "the default receive buffer cannot hold the default headers + body",
    )
    sc.max_request_body_size = 64 * 1024 * 1024
    assert_true(
        sc.recv_buffer_limit() >= 64 * 1024 * 1024 + sc.max_total_header_size,
        "raising the body cap did not raise the receive buffer with it",
    )
    # The field is still a floor a Mojo caller may raise for its own reasons.
    sc.recv_buffer_max = 256 * 1024 * 1024
    assert_equal(sc.recv_buffer_limit(), 256 * 1024 * 1024)



def test_server_config_defaults_are_the_documented_ones() raises:
    """`ServerConfig()` is every server's starting point, and docs/RUNNING.md,
    docs/MOJO_HOST.md and the README state its defaults: a change to one is
    a change to what every deployment gets, so it is made here on purpose
    or not at all."""
    var sc = ServerConfig()
    assert_equal(sc.max_connections, 1024)
    assert_equal(sc.max_keepalive_requests, 1000)
    assert_equal(sc.recv_buffer_max, 2 * 1024 * 1024)
    assert_equal(sc.max_request_body_size, 4 * 1024 * 1024)
    assert_equal(sc.max_request_uri_length, 8192)
    assert_equal(sc.max_total_header_size, 32 * 1024)
    assert_equal(sc.header_read_timeout, 10)
    assert_equal(sc.body_read_timeout, 30)
    assert_equal(sc.idle_timeout, 60)
    assert_false(sc.access_log)
    assert_false(sc.enable_metrics)
    assert_equal(sc.sse_heartbeat_ms, 15000)
    assert_equal(sc.app_tick_ms, 0)
    assert_equal(sc.body_size_notice, "")
    assert_equal(sc.body_timeout_notice, "")
    assert_equal(sc.stream_cap_notice, "")
    assert_equal(sc.stream_limit(), 1008)
    assert_true(sc.socket_buffer_size > 0)


def test_a_loop_keeps_a_sixteenth_of_its_slots_for_requests_and_at_most_16() raises:
    """`stream_reserve` (SPEC C20): the slots no stream may take, so a loop
    full of streams still answers its health path. A loop under 16 slots
    keeps none, so a test's small loop holds as many streams as before."""
    var sc = ServerConfig()
    for row in [(1, 0), (15, 0), (16, 1), (64, 4), (255, 15), (256, 16),
                (1024, 16), (65536, 16)]:
        sc.max_connections = row[0]
        assert_equal(sc.stream_reserve(), row[1], String(row[0]))
        assert_equal(sc.stream_limit(), row[0] - row[1])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
