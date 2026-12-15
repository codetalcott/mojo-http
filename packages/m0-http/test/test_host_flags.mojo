"""The Mojo host's command line and its `--doctor` report, without a server.

What `smoke-host-doctor` proves on the wire is the contract -- the doctor
leaves with the code the server leaves with. What is proven here is what
makes that true and what the smoke would only see as a symptom: that a flag
outranks its variable, that the overlay is idempotent (it runs twice in an
application that takes `host_config()`), that only what cannot be READ is a
usage error while a count that cannot be SERVED is a refusal whichever way it
arrived, and that the report's exit code is `host_refusal`'s verdict.
"""

from std.os import setenv, unsetenv
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from m0_server.http import HTTPRequest, HTTPResponse, OK
from m0_server.tls_context import TlsContext, TlsLoad
from m0_host.flags import HostFlags, host_usage, parse_host_flags
from m0_host.host import (
    AppHandler, HostCheck, HostContext, _set_notices, host_checks, host_refusal,
    host_report, load_host_tls,
)
from m0_http.config import AppConfig
from m0_http.parallel_runtime import parallel_runtime_linked
from m0_http.multiworker import EX_CONFIG


struct Plain(AppHandler):
    def __init__(out self):
        pass

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        return Plain()

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return OK("plain")


struct OneProcess(AppHandler):
    def __init__(out self):
        pass

    @staticmethod
    def make(ctx: HostContext) raises -> Self:
        return OneProcess()

    @staticmethod
    def max_workers() -> Int:
        return 1

    def func(mut self, req: HTTPRequest) raises -> HTTPResponse:
        return OK("one")


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for w in words:
        out.append(String(w))
    return out^


def _parse(*words: String) raises -> HostFlags:
    var out = List[String]()
    for w in words:
        out.append(String(w))
    return parse_host_flags(out, AppConfig())


def _refused(*words: String) -> String:
    """The usage error a command line earns, or empty if it was read."""
    var out = List[String]()
    for w in words:
        out.append(String(w))
    try:
        _ = parse_host_flags(out, AppConfig())
    except e:
        return String(e)
    return String("")


def test_a_flag_outranks_its_variable_which_outranks_the_default() raises:
    """Flag > env > default, m0serve's precedence.

    covers: E30
    """
    assert_equal(_parse().config.port, 8080)
    _ = setenv("M0_PORT", "9001", True)
    _ = setenv("M0_WORKERS", "3", True)
    var env_only = _parse()
    var both = _parse("--port", "9002")
    _ = unsetenv("M0_PORT")
    _ = unsetenv("M0_WORKERS")
    assert_equal(env_only.config.port, 9001)
    assert_equal(both.config.port, 9002)
    # A variable no flag named is still read.
    assert_equal(both.config.workers, 3)


def test_both_spellings_of_a_value_are_read() raises:
    var spaced = _parse("--workers", "4", "--host", "localhost")
    var inline = _parse("--workers=4", "--host=localhost")
    assert_equal(spaced.config.workers, 4)
    assert_equal(inline.config.workers, 4)
    # `localhost` is the loopback literal, as `M0_HOST=localhost` is.
    assert_equal(spaced.config.host, "127.0.0.1")
    assert_equal(inline.config.host, "127.0.0.1")
    # An IPv6 host, bracketed or not, and its bracketed address (review R15).
    var v6 = _parse("--host", "[::]", "--port", "9003")
    assert_equal(v6.config.host, "::")
    assert_equal(v6.config.address(), "[::]:9003")


def test_a_flag_is_as_explicit_as_its_variable() raises:
    """`--workers 1` is "one worker, and I chose that": the `*_set` word a
    zero-config default would consult is set by the flag as by the env."""
    var bare = _parse()
    assert_false(bare.config.workers_set)
    assert_false(bare.config.threads_set)
    assert_false(bare.config.blocking_threads_set)
    var said = _parse("--workers", "1", "--threads", "1", "--blocking-threads", "0")
    assert_true(said.config.workers_set)
    assert_true(said.config.threads_set)
    assert_true(said.config.blocking_threads_set)


def test_every_flag_reaches_its_field() raises:
    var f = _parse(
        "--host", "10.0.0.7", "--port", "81", "--workers", "2", "--threads", "1",
        "--blocking-threads", "3", "--sse-heartbeat-ms", "25000",
        "--app-tick-ms", "40", "--max-keepalive-requests", "0",
        "--max-connections", "4096",
        "--access-log", "--qos", "--spawn-workers", "--doctor",
    )
    assert_equal(f.config.host, "10.0.0.7")
    assert_equal(f.config.port, 81)
    assert_equal(f.config.address(), "10.0.0.7:81")
    assert_equal(f.config.workers, 2)
    assert_equal(f.config.threads, 1)
    assert_equal(f.config.blocking_threads, 3)
    assert_equal(f.config.sse_heartbeat_ms, 25000)
    assert_equal(f.config.app_tick_ms, 40)
    assert_equal(f.config.max_keepalive_requests, 0)
    assert_equal(f.config.max_connections, 4096)
    assert_true(f.config.access_log)
    assert_true(f.config.qos)
    assert_true(f.config.spawn_workers)
    assert_true(f.doctor)
    assert_false(f.help)
    assert_true(_parse("-h").help)
    assert_true(_parse("--help").help)


def test_a_moved_port_moves_the_base_url_unless_it_was_given() raises:
    """An application's banner prints `base_url`; it names the port bound."""
    assert_equal(_parse("--port", "9100").config.base_url, "http://localhost:9100")
    _ = setenv("M0_BASE_URL", "https://example.test", True)
    var given = _parse("--port", "9100")
    _ = unsetenv("M0_BASE_URL")
    assert_equal(given.config.base_url, "https://example.test")


def test_what_cannot_be_read_is_a_usage_error() raises:
    """Strict where the environment is lenient: each of these raises, and
    the caller answers 2 with the usage.

    covers: E30
    """
    assert_true("unknown option --prot" in _refused("--prot", "9"))
    assert_true("unknown option -p" in _refused("-p", "9"))
    assert_true("--port needs a value" in _refused("--port"))
    assert_true("must be a number" in _refused("--port", "abc"))
    assert_true("must be a number" in _refused("--workers", "2x"))
    assert_true("must be a number" in _refused("--workers", "-1"))
    assert_true("must be a number" in _refused("--workers="))
    # A port out of range is read; `host_checks` refuses it with 78 (LF56).
    assert_equal(_refused("--port", "0"), "")
    assert_equal(_refused("--port", "70000"), "")
    assert_true("--host must not be empty" in _refused("--host", " "))
    assert_true("--qos takes no value" in _refused("--qos=1"))
    assert_true("--doctor takes no value" in _refused("--doctor=json"))
    # No positionals: an application's own settings are its own variables.
    assert_true("unexpected argument 'notes.db'" in _refused("notes.db"))
    # M0_PORT=abc, by contrast, is the default port and no error.
    _ = setenv("M0_PORT", "abc", True)
    var lenient = _parse()
    _ = unsetenv("M0_PORT")
    assert_equal(lenient.config.port, 8080)


def test_a_count_that_cannot_be_served_is_a_refusal_not_a_usage_error() raises:
    """`--threads 0` is READ, then refused by the same rule `M0_THREADS=0`
    is: one path, so the two cannot be answered differently.

    covers: E31
    """
    assert_equal(_refused("--threads", "0"), "")
    assert_equal(_refused("--workers", "0"), "")
    var by_flag = host_refusal(_parse("--threads", "0").config)
    _ = setenv("M0_THREADS", "0", True)
    var by_env = host_refusal(AppConfig())
    _ = unsetenv("M0_THREADS")
    assert_true(Bool(by_flag), "--threads 0 was served")
    assert_true(Bool(by_env), "M0_THREADS=0 was served")
    assert_equal(by_flag.value(), by_env.value())
    # Every refusal names its fix, and the fix names both spellings.
    assert_true("--threads (M0_THREADS)" in by_flag.value())
    var both = host_refusal(_parse("--workers", "2", "--threads", "2").config)
    assert_true("mutually exclusive" in both.value())
    assert_true(Bool(host_refusal(_parse("--spawn-workers").config)))


def test_a_port_out_of_range_is_refused_whichever_way_it_came() raises:
    """A port outside 1-65535 is read, then refused with 78 by the `port`
    check, whether `--port` or `M0_PORT` named it (review record LF56).

    The environment took 0 and the host listened on a port the kernel
    chose, while `--port 0` was a usage error: one setting answered two
    ways, where a value that cannot be served is one refusal whichever way
    it arrived (E31). Both are now the same 78, in the same words.

    covers: E31
    """
    _ = setenv("M0_PORT", "0", True)
    var by_env = host_refusal(AppConfig())
    var over = host_refusal(_parse("--port", "8080").config)
    _ = setenv("M0_PORT", "70000", True)
    var high_env = host_refusal(AppConfig())
    _ = unsetenv("M0_PORT")
    var by_flag = host_refusal(_parse("--port", "0").config)
    var high_flag = host_refusal(_parse("--port", "70000").config)
    assert_true(Bool(by_env), "M0_PORT=0 was served")
    assert_true(Bool(by_flag), "--port 0 was served")
    assert_equal(by_flag.value(), by_env.value())
    assert_true("M0_PORT must be 1-65535, got 0" in by_env.value(), by_env.value())
    assert_true("--port (M0_PORT)" in by_env.value(), by_env.value())
    assert_true(Bool(high_env), "M0_PORT=70000 was served")
    assert_true(Bool(high_flag), "--port 70000 was served")
    assert_true("got 70000" in high_env.value(), high_env.value())
    assert_equal(high_flag.value(), high_env.value())
    assert_false(Bool(over), "--port 8080 over M0_PORT=0 was refused")
    assert_false(Bool(host_refusal(AppConfig())), "the default port was refused")


def test_a_listen_address_that_does_not_parse_is_refused() raises:
    """A listen address `parse_address` refuses, such as a host holding a
    `%` (an IPv6 zone), is the `address` check's 78 whether `--host` or
    `M0_HOST` named it, so `--doctor` says what the server does; the
    server used to fail at the bind with 1 while the doctor said 0
    (review record LF48).

    covers: E31
    """
    var by_flag = host_refusal(_parse("--host", "fe80::1%en0").config)
    _ = setenv("M0_HOST", "fe80::1%en0", True)
    var by_env = host_refusal(AppConfig())
    _ = unsetenv("M0_HOST")
    assert_true(Bool(by_flag), "--host fe80::1%en0 was served")
    assert_true(Bool(by_env), "M0_HOST=fe80::1%en0 was served")
    assert_equal(by_flag.value(), by_env.value())
    assert_true("cannot listen on [fe80::1%en0]:8080: " in by_flag.value(), by_flag.value())
    assert_true("'%'" in by_flag.value(), by_flag.value())
    assert_true("--host (M0_HOST)" in by_flag.value(), by_flag.value())
    assert_false(Bool(host_refusal(_parse("--host", "::1").config)), "::1 was refused")
    assert_false(Bool(host_refusal(_parse("--host", "localhost").config)), "localhost was refused")


def _failed_checks(config: AppConfig) -> String:
    """The names of `host_checks`' failures, in order, comma-separated."""
    var checks = host_checks(config)
    var out = String("")
    for i in range(len(checks)):
        if not checks[i].ok:
            if out.byte_length() > 0:
                out += ","
            out += checks[i].name
    return out^


def test_a_port_out_of_range_is_one_failure_not_two() raises:
    """A port past 65535 fails the `port` check alone: `address` parses the
    host with a placeholder port, so it fails only on the host's own cause.
    A bad port with a good host is one failure; a bad port with a bad host
    is two, each named, so the doctor reports every problem at once.

    covers: E31
    """
    assert_equal(_failed_checks(_parse("--port", "70000").config), "port")
    assert_equal(_failed_checks(_parse("--port", "0").config), "port")
    assert_equal(
        _failed_checks(_parse("--port", "0", "--host", "fe80::1%en0").config),
        "port,address",
    )
    assert_equal(_failed_checks(_parse("--host", "fe80::1%en0").config), "address")


def test_prefork_is_refused_when_the_parallel_runtime_is_linked() raises:
    """The verdict with the fact supplied, and the gathered fact only
    checked for consistency: under `mojo run` this test runs inside the
    compiler's process, which maps the runtime once MAX is installed
    beside the toolchain, so what `host_checks` gathers here depends on
    the venv and not on this source (SPEC E32's smoke proves the gathered
    fact on a binary that links it)."""
    var two = _parse("--workers", "2").config.copy()
    var refused = host_refusal(two, parallel_runtime=True)
    assert_true(Bool(refused), "M0_WORKERS=2 beside the parallel runtime was served")
    assert_true("--threads (M0_THREADS)" in refused.value())
    assert_true("fork" in refused.value())
    assert_false(Bool(host_refusal(two, parallel_runtime=False)))
    assert_false(Bool(host_refusal(_parse("--threads", "2").config, parallel_runtime=True)))
    assert_false(Bool(host_refusal(_parse("--workers", "1").config, parallel_runtime=True)))
    # Gathered for itself: the verdict must follow the fact this process
    # reads, whichever way the venv makes it read. The check is present
    # either way, which is what --doctor lists.
    var linked = parallel_runtime_linked()
    var checks = host_checks(two)
    var found = False
    for i in range(len(checks)):
        if checks[i].name == "workers-vs-parallel-runtime":
            found = True
            assert_equal(checks[i].ok, not linked)
            assert_true(("not linked" in checks[i].detail) == (not linked))
    assert_true(found, "workers-vs-parallel-runtime is not among host_checks")


def test_a_connection_count_a_loop_cannot_hold_is_refused_whichever_way_it_came() raises:
    """`--max-connections` and `M0_MAX_CONNECTIONS` are read whatever count
    they name, and one a loop cannot hold -- 0, or above 65536 -- is the
    `max-connections` check's refusal, 78, in the same words both ways, as
    the port's is (E31). A sign or a word is unreadable: the usage, 2.

    covers: E43
    """
    _ = setenv("M0_MAX_CONNECTIONS", "0", True)
    var zero_env = host_refusal(AppConfig())
    var over = host_refusal(_parse("--max-connections", "2048").config)
    _ = setenv("M0_MAX_CONNECTIONS", "65537", True)
    var high_env = host_refusal(AppConfig())
    _ = unsetenv("M0_MAX_CONNECTIONS")
    var zero_flag = host_refusal(_parse("--max-connections", "0").config)
    var high_flag = host_refusal(_parse("--max-connections", "65537").config)
    assert_true(Bool(zero_env), "M0_MAX_CONNECTIONS=0 was served")
    assert_true(Bool(zero_flag), "--max-connections 0 was served")
    assert_equal(zero_flag.value(), zero_env.value())
    assert_true(
        "M0_MAX_CONNECTIONS must be 1-65536, got 0" in zero_env.value(), zero_env.value()
    )
    assert_true("--max-connections (M0_MAX_CONNECTIONS)" in zero_env.value(), zero_env.value())
    assert_true(Bool(high_env), "M0_MAX_CONNECTIONS=65537 was served")
    assert_equal(high_flag.value(), high_env.value())
    assert_true("got 65537" in high_flag.value(), high_flag.value())
    assert_false(Bool(over), "--max-connections 2048 over M0_MAX_CONNECTIONS=0 was refused")
    assert_false(Bool(host_refusal(_parse("--max-connections", "65536").config)))
    assert_false(Bool(host_refusal(_parse("--max-connections", "1").config)))
    assert_equal(_failed_checks(_parse("--max-connections", "0").config), "max-connections")
    assert_true("must be a number" in _refused("--max-connections", "-1"))
    assert_true("must be a number" in _refused("--max-connections", "many"))
    # Served, the check says what a loop holds and how many may stream.
    var checks = host_checks(_parse("--max-connections", "64").config)
    assert_equal(checks[7].name, "max-connections")
    assert_true(checks[7].ok)
    assert_equal(checks[7].detail, "64 connections per loop, streams taking up to 60")


def test_the_connection_count_reaches_the_server_config() raises:
    """The count reaches the `ServerConfig` a loop consults, flag over
    variable, as the four other shared fields do: `server_config()` carries
    the variable's, and a given flag outranks a count the application set
    in code, one not given leaving it alone. A count a loop cannot hold is
    never laid on a `ServerConfig` -- the host refuses it first, and an
    application building a `Server` from `server_config()` without the
    host gets the default rather than a loop of no slots.

    covers: E43
    """
    _ = setenv("M0_MAX_CONNECTIONS", "2048", True)
    var from_env = AppConfig().server_config().max_connections
    _ = setenv("M0_MAX_CONNECTIONS", "0", True)
    var zero = AppConfig().server_config().max_connections
    _ = setenv("M0_MAX_CONNECTIONS", "70000", True)
    var high = AppConfig().server_config().max_connections
    _ = setenv("M0_MAX_CONNECTIONS", "many", True)
    var unread = AppConfig()
    _ = unsetenv("M0_MAX_CONNECTIONS")
    assert_equal(from_env, 2048)
    assert_equal(zero, 1024)
    assert_equal(high, 1024)
    assert_equal(unread.max_connections, 1024)
    assert_equal(AppConfig().server_config().max_connections, 1024)

    var sc = AppConfig().server_config()
    sc.max_connections = 5000
    _parse("--port", "9300").apply_to(sc)
    assert_equal(sc.max_connections, 5000)
    _parse("--max-connections", "0").apply_to(sc)
    assert_equal(sc.max_connections, 5000)
    var said = _parse("--max-connections", "2048")
    said.apply_to(sc)
    assert_equal(sc.max_connections, 2048)
    var text = host_report[Plain](said, sc, parallel_runtime=False).render()
    assert_true('"max_connections":2048' in text, text)
    assert_true('"max_connections_per_loop":2048' in text, text)
    assert_true('"stream_limit_per_loop":2032' in text, text)
    assert_true('"max_connections":"flag"' in text, text)


def test_a_loop_says_why_it_refused_naming_the_hosts_settings() raises:
    """The four lines a loop prints once each -- a body over its cap, a
    body that stopped arriving, a stream answered 503 at the reserve, a
    connection that found every slot in use -- set by `serve` after the
    count is fitted, under the host's name and its settings; a line the
    application set itself is kept.

    covers: E43
    """
    var sc = AppConfig().server_config()
    sc.max_connections = 64
    sc.slots_full_notice = String("the application's own")
    _set_notices(sc)
    assert_equal(
        sc.stream_cap_notice,
        "host: a stream was answered 503: streams held 60 of this loop's 64"
        " connections, and the last 4 are kept for requests; raise"
        " --max-connections or M0_MAX_CONNECTIONS, or serve more loops"
        " (--workers, --threads)",
    )
    assert_equal(sc.slots_full_notice, "the application's own")
    assert_true(sc.body_size_notice.startswith("host: a request body over 4 MB"), sc.body_size_notice)
    assert_true("max_request_body_size" in sc.body_size_notice, sc.body_size_notice)
    assert_true("30s after its headers" in sc.body_timeout_notice, sc.body_timeout_notice)
    var fresh = AppConfig().server_config()
    _set_notices(fresh)
    assert_true(
        fresh.slots_full_notice.startswith("host: all 1024 of a loop's connections were in use:"),
        fresh.slots_full_notice,
    )
    assert_true("--max-connections or M0_MAX_CONNECTIONS" in fresh.slots_full_notice)


def test_the_overlay_is_idempotent() raises:
    """`host_config()` applies the command line and `serve` applies it again."""
    var args = _args("--port", "9200", "--workers", "2", "--access-log")
    var once = parse_host_flags(args, AppConfig())
    var twice = parse_host_flags(args, once.config)
    assert_equal(twice.config.port, once.config.port)
    assert_equal(twice.config.base_url, once.config.base_url)
    assert_equal(twice.config.workers, once.config.workers)
    assert_equal(twice.config.workers_set, once.config.workers_set)
    assert_equal(twice.config.access_log, once.config.access_log)


def test_only_a_given_flag_outranks_tuning_the_application_set_in_code() raises:
    """`serve(config, server_config)`: `apps/sim_loop` sets its own tick."""
    var quiet = _parse("--port", "9300")
    var sc = quiet.config.server_config()
    sc.app_tick_ms = 50
    sc.sse_heartbeat_ms = 1234
    quiet.apply_to(sc)
    assert_equal(sc.app_tick_ms, 50)
    assert_equal(sc.sse_heartbeat_ms, 1234)
    var said = _parse("--app-tick-ms", "10", "--access-log", "--max-keepalive-requests", "7")
    said.apply_to(sc)
    assert_equal(sc.app_tick_ms, 10)
    assert_equal(sc.sse_heartbeat_ms, 1234)
    assert_true(sc.access_log)
    assert_equal(sc.max_keepalive_requests, 7)


def test_the_report_says_where_each_value_came_from() raises:
    _ = setenv("M0_WORKERS", "2", True)
    var f = _parse("--port", "9400")
    var port = f.source("--port")
    var workers = f.source("--workers")
    var threads = f.source("--threads")
    _ = unsetenv("M0_WORKERS")
    assert_equal(port, "flag")
    assert_equal(workers, "env")
    assert_equal(threads, "default")


def test_the_checks_are_whole_and_in_the_order_serve_refuses() raises:
    """`host_refusal` is the FIRST failed check, so a configuration that
    trips two is reported by the doctor as the one the server would hit.

    covers: E31
    """
    var clean = host_checks(AppConfig())
    assert_equal(len(clean), 13)
    for i in range(len(clean)):
        assert_true(clean[i].ok, clean[i].name + " failed on a default config")
        assert_equal(clean[i].fix, "")
    assert_equal(clean[0].name, "port")
    assert_equal(clean[1].name, "address")
    assert_equal(clean[2].name, "workers-count")
    assert_equal(clean[5].name, "workers-vs-threads")
    assert_equal(clean[7].name, "max-connections")
    assert_equal(clean[8].name, "pool-vs-application")
    assert_equal(clean[len(clean) - 1].name, "workers-vs-parallel-runtime")
    # Two failures: too many workers for the app, and both modes at once.
    var two = host_checks(_parse("--workers", "2", "--threads", "2").config, 1)
    assert_equal(len(two), 13)
    assert_false(two[3].ok)
    assert_false(two[5].ok)
    var first = host_refusal(_parse("--workers", "2", "--threads", "2").config, 1)
    assert_true(two[3].detail in first.value())
    assert_true("M0_WORKERS=2" in first.value())


def _tls_check(config: AppConfig, tls: TlsLoad = TlsLoad()) raises -> HostCheck:
    var checks = host_checks(config, tls=tls)
    assert_equal(checks[len(checks) - 2].name, "tls")
    return checks[len(checks) - 2].copy()


def test_half_a_tls_pair_is_refused_naming_the_half_given() raises:
    """Either half alone, by flag or by variable: 78, and no library opened
    to say so (`load_host_tls` loads nothing for it).

    covers: H4
    """
    var by_flag = _parse("--tls-cert", "/srv/tls/cert.pem").config.copy()
    assert_false(load_host_tls(by_flag).context.on())
    assert_true(load_host_tls(by_flag).ok())
    var refused = host_refusal(by_flag)
    assert_true(Bool(refused), "half a pair was served")
    assert_true("--tls-cert was given alone" in refused.value(), refused.value())
    assert_true("give both (M0_TLS_CERT and M0_TLS_KEY), or neither" in refused.value(), refused.value())
    _ = setenv("M0_TLS_KEY", "/srv/tls/key.pem", True)
    var by_variable = host_refusal(AppConfig())
    _ = unsetenv("M0_TLS_KEY")
    assert_true(Bool(by_variable), "half a pair was served")
    assert_true("--tls-key was given alone" in by_variable.value(), by_variable.value())
    assert_true(_tls_check(AppConfig()).ok)
    assert_equal(_tls_check(AppConfig()).detail, "plain HTTP")


def test_the_tls_check_says_what_loading_the_pair_found() raises:
    """The refusal is the load's own, with m0serve's fix; a pair that loaded
    is named; and a pair nobody loaded is refused, never served in plain
    HTTP.

    covers: H4, H10
    """
    var pair = _parse("--tls-cert", "/srv/cert.pem", "--tls-key", "/srv/key.pem").config.copy()
    assert_true(pair.tls_given())
    var failed = TlsLoad()
    failed.error = String("the certificate /srv/cert.pem expired")
    var refused = _tls_check(pair, failed)
    assert_false(refused.ok)
    assert_equal(refused.detail, failed.error)
    assert_true("M0_LIBSSL" in refused.fix, refused.fix)
    var loaded = TlsLoad()
    loaded.context = TlsContext(1, True)
    loaded.found = String("/CN=localhost until 2027")
    assert_true(_tls_check(pair, loaded).ok)
    assert_equal(_tls_check(pair, loaded).detail, loaded.found)
    assert_false(_tls_check(pair).ok, "a pair nobody loaded was served")


def test_an_applications_own_context_stands_with_no_pair() raises:
    """A context the application put in its `ServerConfig` is what the host
    serves when neither half of the pair is given, and the check says so;
    replaced by an empty one, that port had answered in plain HTTP.

    covers: H10
    """
    var own = load_host_tls(AppConfig(), TlsContext(1, True))
    assert_true(own.context.on())
    assert_true(_tls_check(AppConfig(), own).ok)
    assert_equal(_tls_check(AppConfig(), own).detail, "the application's own context")


def test_the_tls_flags_outrank_their_variables_and_move_the_base_url() raises:
    """`--tls-cert` over `M0_TLS_CERT`; the address an application prints
    says `https` once both halves are given, whichever way and in whichever
    order the port and the pair arrive, and `M0_BASE_URL` outranks it.

    covers: E30, H10
    """
    _ = setenv("M0_TLS_CERT", "/env/cert.pem", True)
    var one = _parse("--tls-key", "/flag/key.pem", "--port", "9100")
    var both = _parse("--tls-cert", "/flag/cert.pem", "--tls-key", "/flag/key.pem")
    _ = unsetenv("M0_TLS_CERT")
    assert_equal(one.config.tls_cert, "/env/cert.pem")
    assert_equal(one.config.base_url, "https://localhost:9100")
    assert_equal(both.config.tls_cert, "/flag/cert.pem")
    assert_equal(both.config.base_url, "https://localhost:8080")
    assert_equal(_parse("--tls-cert", "/flag/cert.pem").config.base_url, "http://localhost:8080")
    _ = setenv("M0_BASE_URL", "http://example.test", True)
    var given = _parse("--tls-cert", "/c.pem", "--tls-key", "/k.pem")
    _ = unsetenv("M0_BASE_URL")
    assert_equal(given.config.base_url, "http://example.test")
    # One the application set in code stands too, and a second overlay of
    # the same command line (`serve` after `host_config`) changes nothing.
    var pair: List[String] = ["--port", "9100", "--tls-cert", "/c.pem", "--tls-key", "/k.pem"]
    var again = parse_host_flags(pair, parse_host_flags(pair, AppConfig()).config)
    assert_equal(again.config.base_url, "https://localhost:9100")
    var own = AppConfig()
    own.base_url = String("http://notes.test")
    var kept = parse_host_flags(List[String](pair[2:]), own)
    assert_equal(kept.config.base_url, "http://notes.test")
    with assert_raises(contains="--tls-key needs a path"):
        _ = _parse("--tls-key", " ")


def test_the_doctor_leaves_with_the_servers_code() raises:
    """0 where `serve` would bind, 78 where it would refuse -- from the same
    checks -- and the application's own limit is part of it. The parallel
    runtime's fact is pinned to "not linked", since under `mojo run` the
    process may map it whatever this source imports.

    covers: E31
    """
    var ok = _parse("--workers", "2", "--blocking-threads", "3")
    var served = host_report[Plain](ok, ok.config.server_config(), parallel_runtime=False)
    assert_equal(served.exit_code(), 0)
    assert_true(served.ok())
    var text = served.render()
    assert_true(text.startswith('{"m0_host":"1","ok":true,"exit":0'), text)
    assert_true('"mode":"prefork"' in text, text)
    assert_true('"loops":2' in text, text)
    assert_true('"handler_threads":6' in text, text)
    assert_true('"workers":"flag"' in text, text)
    assert_true('"threads":"default"' in text, text)

    # The same line against an application whose state is one process's.
    var refused = host_report[OneProcess](ok, ok.config.server_config())
    assert_equal(refused.exit_code(), EX_CONFIG)
    var why = refused.render()
    assert_true('"ok":false,"exit":78' in why, why)
    assert_true('"name":"workers-vs-application","ok":false' in why, why)
    assert_true('"fix":"set --workers (M0_WORKERS) to 1 or fewer"' in why, why)
    assert_true('"max_workers":1' in why, why)

    var threads = _parse("--threads", "4")
    var t = host_report[Plain](threads, threads.config.server_config(), parallel_runtime=False).render()
    assert_true('"mode":"threads"' in t, t)
    assert_true('"loops":4' in t, t)
    var one = _parse()
    assert_true(
        '"mode":"single"' in host_report[Plain](one, one.config.server_config(), parallel_runtime=False).render()
    )


def test_the_usage_names_every_flag_and_its_variable() raises:
    var text = host_usage("server")
    var flags = _args(
        "--host", "--port", "--workers", "--threads", "--blocking-threads",
        "--access-log", "--sse-heartbeat-ms", "--app-tick-ms",
        "--max-keepalive-requests", "--max-connections", "--qos",
        "--spawn-workers", "--tls-cert", "--tls-key", "--doctor", "--help",
    )
    for i in range(len(flags)):
        assert_true(flags[i] in text, flags[i] + " is missing from the usage")
        # ...and every one of them parses: the usage and the parser agree.
        if flags[i] != "--help" and flags[i] != "--doctor":
            assert_true(
                "unknown option" not in _refused(flags[i], "1"),
                flags[i] + " is in the usage and unknown to the parser",
            )
    assert_true("M0_MAX_KEEPALIVE_REQUESTS" in text)
    assert_true("M0_MAX_CONNECTIONS" in text)
    assert_true("M0_TLS_CERT" in text)
    assert_true("M0_TLS_KEY" in text)
    assert_true(text.startswith("usage: server [OPTIONS]"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
