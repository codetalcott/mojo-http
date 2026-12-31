"""Tests for `m0serve`'s argument parsing.

Deliberately no interpreter here, same charter as `test_environ`: the parser
is a pure function from a list of strings to `ServeOptions`, and keeping it
that way is what lets a typo in a flag be caught without starting Python.
What is NOT reachable here is what `m0serve` does with the result — binding,
forking, loading the application — which `smoke-serve` pins.
"""

from std.os import setenv
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from m0_server.c.socket import SOMAXCONN

from src.cli import (
    DEFAULT_REPLAY_FRAMES,
    slots_full_notice,
    ServeOptions,
    parse_args,
    parse_app_spec,
    parse_size,
    parse_int,
    parse_static_header,
    static_header_set,
    format_size,
    usage,
    zero_config_topology,
    default_blocking_threads,
    resolve_blocking_threads,
    use_asgi_executor,
    loop_inversion_topology,
    effective_cpus,
    usable_cpus,
    clamp_cpus,
    parse_cpus_allowed,
    parse_cgroup_cpu_max,
    parse_cgroup_v1_quota,
    discovery_specs,
    match_mount,
    compiled_mount_threads_needed,
    wsgi_lanes_unserved,
    mounts_need_threads,
    pool_is_default,
    parallel_runtime_forked,
    supervised,
    forks_without_exec,
    pg_listen_forked,
    pool_thread_count,
    serves_offloaded,
    DEFAULT_PORT,
    EXIT_CONFIG,
    M0SERVE_VERSION,
    MAX_AUTO_BLOCKING_THREADS,
)
from src.checks import CheckFacts, first_refusal, flag_checks
from m0_http.config import AppConfig
from m0_server.server_config import ServerConfig


def _seed() -> ServeOptions:
    """Hard defaults only; the environment is never consulted by these tests."""
    return ServeOptions()


def _prefixes(a: String, b: String = String("\x00none")) -> List[String]:
    """Mount-prefix lists for the matcher tests. Built by append: an
    `Array[String, N]` cannot be materialised at run time on this toolchain
    (see the note above `_takes_value` in cli.mojo)."""
    var out = List[String]()
    out.append(a)
    if b != String("\x00none"):
        out.append(b)
    return out^


def _parse(args: List[String]) raises -> ServeOptions:
    return parse_args(args, _seed())


def _fails(args: List[String]) -> Bool:
    """Whether the parser rejects `args` — the usage-error path."""
    try:
        _ = parse_args(args, _seed())
        return False
    except:
        return True


# --- the positional ----------------------------------------------------------


def test_positional_module_and_attribute() raises:
    var opts = _parse([String("myproject.wsgi:app")])
    assert_equal(opts.module, "myproject.wsgi")
    assert_equal(opts.attribute, "app")
    assert_equal(opts.spec(), "myproject.wsgi:app")


def test_attribute_defaults_to_application() raises:
    """`myproject.wsgi` alone means `myproject.wsgi:application`, as gunicorn."""
    var opts = _parse([String("myproject.wsgi")])
    assert_equal(opts.module, "myproject.wsgi")
    assert_equal(opts.attribute, "application")


def test_missing_positional_is_an_error() raises:
    assert_true(_fails(List[String]()))
    assert_true(_fails([String("--port"), String("8080")]))


def test_two_positionals_is_an_error() raises:
    assert_true(_fails([String("a.wsgi"), String("b.wsgi")]))


def test_app_spec_rejects_empty_halves() raises:
    for bad in [String(""), String(":application"), String("mod:"), String("  ")]:
        var rejected = False
        try:
            _ = parse_app_spec(bad)
        except:
            rejected = True
        assert_true(rejected, "accepted '" + bad + "'")


def test_help_and_version_need_no_positional() raises:
    assert_true(_parse([String("--help")]).show_help)
    assert_true(_parse([String("-h")]).show_help)
    assert_true(_parse([String("--version")]).show_version)
    assert_true(_parse([String("-V")]).show_version)


# --- precedence: flag over seed ----------------------------------------------


def test_port_flag_overrides_seed() raises:
    var seed = _seed()
    seed.port = 8080
    var opts = parse_args([String("m.wsgi"), String("--port"), String("9000")], seed)
    assert_equal(opts.port, 9000)


def test_seed_is_kept_when_no_flag_names_it() raises:
    var seed = _seed()
    seed.port = 8080
    seed.host = String("10.0.0.1")
    seed.workers = 3
    seed.access_log = True
    var opts = parse_args([String("m.wsgi")], seed)
    assert_equal(opts.port, 8080)
    assert_equal(opts.host, "10.0.0.1")
    assert_equal(opts.workers, 3)
    assert_true(opts.access_log)


def test_a_copy_of_the_options_owns_its_lists() raises:
    """`parse_args` starts from `seed.copy()` and appends to the copy's lists,
    so a copy must own them: rewriting or growing one leaves the original
    alone. The copy and the move are the compiler's."""
    var seed = _seed()
    seed.mount_prefixes.append(String("/api"))
    seed.reload_dirs.append(String("/src"))
    var copied = seed.copy()
    assert_equal(len(copied.mount_prefixes), 1)
    assert_equal(len(copied.reload_dirs), 1)
    copied.mount_prefixes[0] = String("/other")
    copied.reload_dirs.append(String("/more"))
    copied.host = String("10.0.0.9")
    assert_equal(seed.mount_prefixes[0], "/api")
    assert_equal(len(seed.reload_dirs), 1)
    assert_equal(seed.host, "127.0.0.1")
    var moved = copied^
    assert_equal(len(moved.mount_prefixes), 1)
    assert_equal(moved.mount_prefixes[0], "/other")
    assert_equal(len(moved.reload_dirs), 2)
    assert_equal(moved.host, "10.0.0.9")


def test_equals_form_is_accepted() raises:
    var opts = _parse([String("m.wsgi"), String("--port=9000"), String("--host=127.0.0.1")])
    assert_equal(opts.port, 9000)
    assert_equal(opts.host, "127.0.0.1")


# --- strictness: a typed flag is told, not defaulted -------------------------


def test_non_numeric_port_is_an_error() raises:
    """Unlike `M0_PORT=80eighty`, which `_parse_int_env` silently defaults."""
    assert_true(_fails([String("m.wsgi"), String("--port"), String("80eighty")]))


def test_a_port_out_of_range_is_read_not_a_usage_error() raises:
    """`--port 0` and `--port 65536` are read: the `port` check refuses
    them with 78, as it refuses `M0_PORT` (review record LF56)."""
    assert_false(_fails([String("m.wsgi"), String("--port"), String("0")]))
    assert_equal(_parse([String("m.wsgi"), String("--port"), String("0")]).port, 0)
    assert_equal(_parse([String("m.wsgi"), String("--port"), String("65536")]).port, 65536)
    assert_equal(_parse([String("m.wsgi"), String("--port"), String("65535")]).port, 65535)


def test_workers_below_one_is_an_error() raises:
    assert_true(_fails([String("m.wsgi"), String("--workers"), String("0")]))
    assert_equal(_parse([String("m.wsgi"), String("--workers"), String("4")]).workers, 4)


def test_threads_flag_and_its_floor() raises:
    assert_equal(_parse([String("m.wsgi")]).threads, 1)
    assert_equal(_parse([String("m.wsgi"), String("--threads"), String("4")]).threads, 4)
    assert_true(_fails([String("m.wsgi"), String("--threads"), String("0")]))
    assert_true(_fails([String("m.wsgi"), String("--threads"), String("four")]))


def test_unknown_option_is_an_error() raises:
    assert_true(_fails([String("m.wsgi"), String("--bogus")]))
    assert_true(_fails([String("m.wsgi"), String("-x")]))


def test_missing_value_at_the_end_is_an_error() raises:
    assert_true(_fails([String("m.wsgi"), String("--port")]))


def test_boolean_flag_refuses_a_value() raises:
    assert_true(_fails([String("m.wsgi"), String("--metrics=yes")]))


def _with_byte(before: String, byte: Int, after: String) -> String:
    """`before`, one raw byte, then `after`: an argument that is not UTF-8,
    which nothing stops argv from carrying."""
    var b = List[UInt8]()
    for c in before.as_bytes():
        b.append(c)
    b.append(UInt8(byte))
    for c in after.as_bytes():
        b.append(c)
    return String(unsafe_from_utf8=Span(b))


def test_an_argument_that_is_not_utf8_is_read_not_trapped() raises:
    """`argv` is bytes. `parse_args` cut `--name=value` with a
    codepoint-checked slice, so a value opening with a byte that continues
    a UTF-8 sequence trapped the process, where the Mojo host's copy of the
    same loop cut by bytes and read it. One reader now (`m0_http.cmdline`);
    the positional's `:` and the `=` of `--static` and `--mount` are cut by
    bytes too."""
    var odd = _with_byte("", 0x80, "x")
    assert_equal(_parse([String("m.wsgi"), String("--app-dir=") + odd]).app_dir, odd)
    var spec = _parse([String("mod:") + odd])
    assert_equal(spec.module, "mod")
    assert_equal(spec.attribute, odd)
    var static = _parse([String("m.wsgi"), String("--static=/s=") + odd])
    assert_equal(static.static_prefixes[0], "/s")
    assert_equal(static.static_dirs[0], odd)
    var mounted = _parse([String("--mount=/m=") + odd])
    assert_equal(mounted.mount_prefixes[0], "/m")
    assert_equal(mounted.mount_modules[0], odd)


# --- host, app-dir -----------------------------------------------------------


def test_host_flag_and_address() raises:
    var opts = _parse([String("m.wsgi"), String("--host"), String("127.0.0.1"), String("--port"), String("81")])
    assert_equal(opts.address(), "127.0.0.1:81")


def test_host_localhost_means_loopback() raises:
    assert_equal(_parse([String("m.wsgi"), String("--host"), String("localhost")]).host, "127.0.0.1")


def test_an_ipv6_host_and_its_address() raises:
    """`--host ::` listens on both families, and its address is bracketed:
    `:::81` does not parse (review R15). `[::1]`, as in a URL, is `::1`."""
    var opts = _parse([String("m.wsgi"), String("--host"), String("::"), String("--port"), String("81")])
    assert_equal(opts.host, "::")
    assert_equal(opts.address(), "[::]:81")
    opts = _parse([String("m.wsgi"), String("--host"), String("[::1]"), String("--port"), String("81")])
    assert_equal(opts.host, "::1")
    assert_equal(opts.address(), "[::1]:81")


def test_app_dir_defaults_to_dot() raises:
    """The default uvicorn uses, and a necessary one: an embedded interpreter
    has no '' on sys.path, so without it `m0serve myproject.wsgi` from the
    project directory could not import the module."""
    assert_equal(_parse([String("m.wsgi")]).app_dir, ".")


def test_app_dir_flag() raises:
    assert_equal(
        _parse([String("m.wsgi"), String("--app-dir"), String("/srv/app")]).app_dir,
        "/srv/app",
    )


# --- static mounts -----------------------------------------------------------


def test_static_mount_splits_on_the_first_equals() raises:
    """A directory may contain '='; only the first one is the separator."""
    var opts = _parse([String("m.wsgi"), String("--static"), String("/s/=a=b")])
    assert_equal(len(opts.static_prefixes), 1)
    assert_equal(opts.static_prefixes[0], "/s/")
    assert_equal(opts.static_dirs[0], "a=b")


def test_static_mounts_accumulate() raises:
    var opts = _parse([
        String("m.wsgi"),
        String("--static"), String("/static/=./static"),
        String("--static=/media/=./media"),
    ])
    assert_equal(len(opts.static_prefixes), 2)
    assert_equal(opts.static_prefixes[1], "/media/")
    assert_equal(opts.static_dirs[1], "./media")


def test_static_prefix_must_start_with_a_slash() raises:
    assert_true(_fails([String("m.wsgi"), String("--static"), String("static=./static")]))


def test_static_without_equals_or_dir_is_an_error() raises:
    assert_true(_fails([String("m.wsgi"), String("--static"), String("/static/")]))
    assert_true(_fails([String("m.wsgi"), String("--static"), String("/static/=")]))


def test_static_cache_control_flag() raises:
    var opts = _parse([String("m.wsgi"), String("--static-cache-control"), String("public, max-age=60")])
    assert_equal(opts.static_cache_control, "public, max-age=60")


# --- booleans and sizes ------------------------------------------------------


def test_access_log_and_metrics_are_boolean_flags() raises:
    var opts = _parse([String("m.wsgi"), String("--access-log"), String("--metrics")])
    assert_true(opts.access_log)
    assert_true(opts.metrics)
    var plain = _parse([String("m.wsgi")])
    assert_false(plain.access_log)
    assert_false(plain.metrics)


def test_realtime_is_off_by_default() raises:
    """The hold machinery costs two slot arrays; nobody gets it unasked."""
    assert_false(_parse([String("m.wsgi")]).realtime)
    assert_true(_parse([String("m.wsgi"), String("--realtime")]).realtime)


def test_health_path_is_empty_until_asked_for() raises:
    """Empty means the application owns every path, `/health` included."""
    assert_equal(_parse([String("m.wsgi")]).health_path, String(""))
    var opts = _parse(
        [String("m.wsgi"), String("--health-path"), String("/healthz")]
    )
    assert_equal(opts.health_path, String("/healthz"))


def test_reload_is_off_by_default() raises:
    """A development flag: nobody gets a file watcher unasked."""
    assert_false(_parse([String("m.wsgi")]).reload)
    assert_true(_parse([String("m.wsgi"), String("--reload")]).reload)


def test_reload_dirs_default_to_empty() raises:
    """Empty means `--app-dir`; the entry point resolves that, not the parser.

    The parser never reads the environment or the filesystem, so it cannot
    substitute the default here without becoming impure.
    """
    assert_equal(len(_parse([String("m.wsgi")]).reload_dirs), 0)


def test_reload_dirs_accumulate() raises:
    var opts = _parse([
        String("m.wsgi"),
        String("--reload-dir"), String("/one"),
        String("--reload-dir=/two"),
    ])
    assert_equal(len(opts.reload_dirs), 2)
    assert_equal(opts.reload_dirs[0], String("/one"))
    assert_equal(opts.reload_dirs[1], String("/two"))


def test_reload_dir_rejects_an_empty_value() raises:
    assert_true(_fails([String("m.wsgi"), String("--reload-dir"), String("")]))
    assert_true(_fails([String("m.wsgi"), String("--reload-dir")]))


def test_health_path_must_be_a_path() raises:
    """A value that is not rooted would never match a request target."""
    assert_true(
        _fails([String("m.wsgi"), String("--health-path"), String("health")])
    )
    assert_true(_fails([String("m.wsgi"), String("--health-path")]))


def test_max_body_default_is_minus_one() raises:
    """-1 means "leave ServerConfig's default alone", not "no limit"."""
    assert_equal(_parse([String("m.wsgi")]).max_body, -1)


def test_max_body_accepts_suffixes() raises:
    assert_equal(parse_size(String("4194304")), 4194304)
    assert_equal(parse_size(String("512k")), 512 * 1024)
    assert_equal(parse_size(String("64M")), 64 * 1024 * 1024)
    assert_equal(parse_size(String("1g")), 1024 * 1024 * 1024)
    assert_equal(parse_size(String(" 2k ")), 2048)
    assert_equal(_parse([String("m.wsgi"), String("--max-body"), String("1k")]).max_body, 1024)


def test_max_body_too_large_for_an_int_is_refused_not_wrapped() raises:
    """`17179869184g` is 2^64, which wrapped to 0 (every body a 413);
    `9999999999g` wrapped negative and left the default with nothing said.
    The largest size that fits is still read.

    covers: C1
    """
    for big in [String("17179869184g"), String("9999999999g"), String("9223372036854775807k")]:
        assert_true(
            _fails([String("m.wsgi"), String("--max-body"), big]),
            "accepted '" + big + "'",
        )
    assert_equal(parse_size(String("8589934591g")), 8589934591 * 1024 * 1024 * 1024)


def test_max_body_junk_is_an_error() raises:
    for bad in [String(""), String("k"), String("12x"), String("-1"), String("1.5m")]:
        var rejected = False
        try:
            _ = parse_size(bad)
        except:
            rejected = True
        assert_true(rejected, "accepted '" + bad + "'")


def test_parse_int_is_strict() raises:
    assert_equal(parse_int(String(" 42 "), "n"), 42)
    var rejected = False
    try:
        _ = parse_int(String("4 2"), "n")
    except:
        rejected = True
    assert_true(rejected)


# --- the ServerConfig mapping ------------------------------------------------


def _clear_env():
    for name in [
        String("M0_HOST"), String("M0_PORT"), String("M0_WORKERS"), String("M0_THREADS"),
        String("M0_ACCESS_LOG"), String("M0_SSE_HEARTBEAT_MS"), String("M0_APP_TICK_MS"),
        String("M0_BLOCKING_THREADS"), String("M0_QOS"), String("M0_SPAWN_WORKERS"),
        String("M0_MAX_KEEPALIVE_REQUESTS"), String("M0_MAX_BODY"),
        String("M0_BODY_TIMEOUT"), String("M0_REPLAY_FRAMES"),
        String("M0_MAX_CONNECTIONS"), String("M0_THREAD_HEADER"),
        String("M0_WS_ORIGIN"), String("M0_RECLAIM"),
        String("M0_EXECUTOR_INFLIGHT"), String("M0_BACKLOG"),
        String("M0_QUEUE_TIMEOUT"), String("M0_HTTP2"),
    ]:
        _ = setenv(name, "", True)


def test_server_config_leaves_body_cap_alone_when_unset() raises:
    _clear_env()
    var opts = _parse([String("m.wsgi")])
    var sc = opts.server_config(AppConfig())
    var plain = AppConfig().server_config()
    assert_equal(sc.max_request_body_size, plain.max_request_body_size)
    assert_false(sc.enable_metrics)


def test_server_config_applies_max_body_and_metrics() raises:
    _clear_env()
    var opts = _parse([String("m.wsgi"), String("--max-body"), String("1k"), String("--metrics")])
    var sc = opts.server_config(AppConfig())
    assert_equal(sc.max_request_body_size, 1024)
    assert_true(sc.enable_metrics)


def test_max_keepalive_requests_default_is_minus_one() raises:
    """-1 means "leave the environment's cap or its default alone"."""
    assert_equal(_parse([String("m.wsgi")]).max_keepalive_requests, -1)


def test_max_keepalive_requests_parses_and_zero_means_never() raises:
    assert_equal(
        _parse([String("m.wsgi"), String("--max-keepalive-requests"), String("1000")]).max_keepalive_requests,
        1000,
    )
    assert_equal(
        _parse([String("m.wsgi"), String("--max-keepalive-requests"), String("0")]).max_keepalive_requests,
        0,
    )


def test_max_keepalive_requests_rejects_junk_and_negatives() raises:
    for bad in [String(""), String("x"), String("-1"), String("1k")]:
        assert_true(
            _fails([String("m.wsgi"), String("--max-keepalive-requests"), bad]),
            "--max-keepalive-requests accepted '" + bad + "'",
        )


def test_server_config_applies_max_keepalive_requests_over_the_environment() raises:
    """The flag wins over M0_MAX_KEEPALIVE_REQUESTS; absent, the environment's
    value reaches ServerConfig; absent both, the default does."""
    _clear_env()
    var flagged = _parse([String("m.wsgi"), String("--max-keepalive-requests"), String("0")])
    assert_equal(flagged.server_config(AppConfig()).max_keepalive_requests, 0)
    var unflagged = _parse([String("m.wsgi")])
    var base = AppConfig()
    assert_equal(unflagged.server_config(base).max_keepalive_requests, base.max_keepalive_requests)
    assert_equal(base.max_keepalive_requests, ServerConfig().max_keepalive_requests)


def test_body_timeout_parses_and_reaches_the_server_config() raises:
    """`--body-timeout` sets `body_read_timeout`; 0 turns the body timer off,
    and unset (-1) leaves the default of 30 s alone."""
    _clear_env()
    assert_equal(_parse([String("m.wsgi")]).body_timeout, -1)
    var unflagged = _parse([String("m.wsgi")]).server_config(AppConfig())
    assert_equal(unflagged.body_read_timeout, ServerConfig().body_read_timeout)
    assert_equal(ServerConfig().body_read_timeout, 30)
    var two = _parse([String("m.wsgi"), String("--body-timeout"), String("2")])
    assert_equal(two.body_timeout, 2)
    assert_equal(two.server_config(AppConfig()).body_read_timeout, 2)
    var off = _parse([String("m.wsgi"), String("--body-timeout"), String("0")])
    assert_equal(off.server_config(AppConfig()).body_read_timeout, 0)


def test_body_timeout_rejects_junk_and_negatives() raises:
    for bad in [String(""), String("x"), String("-1"), String("2s")]:
        assert_true(
            _fails([String("m.wsgi"), String("--body-timeout"), bad]),
            "--body-timeout accepted '" + bad + "'",
        )


def test_server_config_keeps_env_access_log_when_flag_absent() raises:
    """The flag can only turn logging on; it must not turn M0_ACCESS_LOG off."""
    _clear_env()
    _ = setenv("M0_ACCESS_LOG", "1", True)
    var opts = _parse([String("m.wsgi")])
    assert_true(opts.server_config(AppConfig()).access_log)
    _clear_env()


# --- the environment seed ----------------------------------------------------


def test_from_env_reads_host_port_workers() raises:
    _clear_env()
    _ = setenv("M0_HOST", "127.0.0.1", True)
    _ = setenv("M0_PORT", "8123", True)
    _ = setenv("M0_WORKERS", "2", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.host, "127.0.0.1")
    assert_equal(seed.port, 8123)
    assert_equal(seed.workers, 2)
    _ = setenv("M0_THREADS", "3", True)
    assert_equal(ServeOptions.from_env().threads, 3)
    # And a flag still wins over it.
    var opts = parse_args([String("m.wsgi"), String("--port"), String("9")], seed)
    assert_equal(opts.port, 9)
    assert_equal(opts.host, "127.0.0.1")
    _clear_env()


def test_static_header_parses_trims_and_repeats() raises:
    """`--static-header 'Name: value'`, repeatable, the whitespace around
    either side trimmed as a field's is."""
    var opts = _parse(
        [String("m.wsgi"), String("--static-header"),
         String("Referrer-Policy: strict-origin-when-cross-origin"),
         String("--static-header"), String("  X-Frame-Options:DENY  ")]
    )
    assert_equal(len(opts.static_header_names), 2)
    assert_equal(opts.static_header_names[0], "Referrer-Policy")
    assert_equal(opts.static_header_values[0], "strict-origin-when-cross-origin")
    assert_equal(opts.static_header_names[1], "X-Frame-Options")
    assert_equal(opts.static_header_values[1], "DENY")
    var built = static_header_set(opts)
    assert_equal(built.count(), 2)
    assert_equal(built["referrer-policy"], "strict-origin-when-cross-origin")
    # nosniff may be named, and replaces the mount's default.
    var own = _parse(
        [String("m.wsgi"), String("--static-header"),
         String("X-Content-Type-Options: nosniff")]
    )
    assert_equal(own.static_header_names[0], "X-Content-Type-Options")


def test_static_header_refusals() raises:
    """Refused at the command line (exit 2), never sent wrong: no colon, a
    name that is not a token, a control character anywhere, a name the
    static server sets itself, Cache-Control, and a name given twice in any
    case."""
    for bad in [
        String("Referrer-Policy"),
        String(": no-referrer"),
        String("Referrer Policy: x"),
        String("X-A\x01: b"),
        String("X-A: b\r\nX-B: c"),
        String("X-A: b\nc"),
        String("X-A: b\x00"),
        String("Content-Length: 5"),
        String("content-type: text/html"),
        String("ETag: x"),
        String("Content-Range: bytes 0-1/2"),
        String("Transfer-Encoding: chunked"),
        String("Last-Modified: x"),
        String("Accept-Ranges: none"),
        String("Date: x"),
        String("Connection: close"),
        String("Allow: DELETE"),
        String("Cache-Control: no-store"),
    ]:
        assert_true(
            _fails([String("m.wsgi"), String("--static-header"), bad]),
            "--static-header accepted '" + bad + "'",
        )
    assert_true(
        _fails(
            [String("m.wsgi"), String("--static-header"), String("X-A: 1"),
             String("--static-header"), String("x-a: 2")]
        ),
        "a repeated --static-header name was accepted",
    )


def test_static_header_cache_control_points_to_its_flag() raises:
    try:
        _ = parse_static_header(String("Cache-Control: no-store"), List[String]())
        assert_true(False, "Cache-Control was accepted")
    except e:
        assert_true("--static-cache-control" in String(e), String(e))


def test_from_env_reads_the_body_limits() raises:
    """`M0_MAX_BODY` and `M0_BODY_TIMEOUT` are the flags' environment forms,
    read with the flags' parsers, and a flag still wins over each."""
    _clear_env()
    _ = setenv("M0_MAX_BODY", "8m", True)
    _ = setenv("M0_BODY_TIMEOUT", "7", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.max_body, 8 * 1024 * 1024)
    assert_equal(seed.body_timeout, 7)
    assert_equal(len(seed.env_ignored), 0)
    var sc = seed.server_config(AppConfig())
    assert_equal(sc.max_request_body_size, 8 * 1024 * 1024)
    assert_equal(sc.body_read_timeout, 7)
    var opts = parse_args(
        [String("m.wsgi"), String("--max-body"), String("1k"),
         String("--body-timeout"), String("0")],
        seed,
    )
    assert_equal(opts.server_config(AppConfig()).max_request_body_size, 1024)
    assert_equal(opts.server_config(AppConfig()).body_read_timeout, 0)
    _clear_env()


def test_from_env_ignores_a_body_limit_too_large_for_an_int_and_says_so() raises:
    """`M0_MAX_BODY=17179869184g` is unreadable like `64mb`: the 4 MB cap
    stands and `env_ignored` names it, where it wrapped to a 0-byte cap.

    covers: C1
    """
    _clear_env()
    _ = setenv("M0_MAX_BODY", "17179869184g", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.max_body, -1)
    assert_equal(len(seed.env_ignored), 1)
    assert_equal(
        seed.env_ignored[0],
        "ignoring M0_MAX_BODY='17179869184g', not a size like 4m or 4194304;"
        " using 4m",
    )
    _clear_env()


def test_from_env_ignores_an_unreadable_body_limit_and_says_so() raises:
    """Lenient as every `M0_*` variable is, but not silent: `64mb` keeps the
    4 MB cap, and the note names the variable, the value and the cap."""
    _clear_env()
    _ = setenv("M0_MAX_BODY", "64mb", True)
    _ = setenv("M0_BODY_TIMEOUT", "7s", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.max_body, -1)
    assert_equal(seed.body_timeout, -1)
    assert_equal(len(seed.env_ignored), 2)
    assert_equal(
        seed.env_ignored[0],
        "ignoring M0_MAX_BODY='64mb', not a size like 4m or 4194304; using 4m",
    )
    assert_equal(
        seed.env_ignored[1],
        "ignoring M0_BODY_TIMEOUT='7s', not a whole number of seconds; using 30",
    )
    var sc = seed.server_config(AppConfig())
    assert_equal(sc.max_request_body_size, ServerConfig().max_request_body_size)
    assert_equal(sc.body_read_timeout, ServerConfig().body_read_timeout)
    _clear_env()


def test_from_env_says_which_lenient_values_it_ignored() raises:
    """`AppConfig` falls back from a number that is not digits and reads a
    switch it does not recognise as off; `from_env` says so for each, and
    says nothing for a value it used."""
    _clear_env()
    _ = setenv("M0_PORT", "80eighty", True)
    _ = setenv("M0_ACCESS_LOG", "yes", True)
    _ = setenv("M0_WORKERS", "2", True)
    _ = setenv("M0_QOS", "0", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.port, DEFAULT_PORT)
    assert_false(seed.access_log)
    assert_equal(seed.workers, 2)
    assert_equal(len(seed.env_ignored), 2)
    assert_equal(
        seed.env_ignored[0],
        "ignoring M0_PORT='80eighty', not a whole number; using 8000",
    )
    assert_equal(
        seed.env_ignored[1],
        "ignoring M0_ACCESS_LOG='yes', not true, 1, false or 0; using off",
    )
    _clear_env()
    assert_equal(len(ServeOptions.from_env().env_ignored), 0)


def test_from_env_names_a_number_too_large_for_an_int() raises:
    """A number whose digits overflow an `Int` is unreadable (review record
    LF49): `AppConfig` falls back from it, and `from_env` says so, naming
    the largest it reads. It used to wrap, so `M0_PORT=18446744073709551696`
    served on port 80 with nothing said.

    covers: F19
    """
    _clear_env()
    _ = setenv("M0_PORT", "18446744073709551696", True)
    _ = setenv("M0_WORKERS", "9223372036854775808", True)
    # Cleared on every path: a failed assertion must not leave the two
    # variables set for the tests after it.
    try:
        var seed = ServeOptions.from_env()
        assert_equal(seed.port, DEFAULT_PORT)
        assert_equal(seed.workers, 1)
        assert_equal(len(seed.env_ignored), 2)
        assert_equal(
            seed.env_ignored[0],
            "ignoring M0_PORT='18446744073709551696', not a whole number up to"
            " 9223372036854775807; using 8000",
        )
        assert_equal(
            seed.env_ignored[1],
            "ignoring M0_WORKERS='9223372036854775808', not a whole number up to"
            " 9223372036854775807; using 1",
        )
    finally:
        _clear_env()


def test_a_port_out_of_range_is_refused_whichever_way_it_came() raises:
    """A port outside 1-65535 is refused with 78 by the `port` check,
    whether `M0_PORT` or `--port` named it (review record LF56).

    The environment took 0, and m0serve served on a port the kernel chose
    while its startup line said `:0`; `--port 0` was a usage error, exit 2.
    Both are now the one check's 78, in the same words, and a port above
    65535 likewise, where the variable's failed at the bind.

    covers: M2
    """
    var facts = CheckFacts(False, False, True)
    _clear_env()
    _ = setenv("M0_PORT", "0", True)
    var seed = ServeOptions.from_env()
    var by_env = first_refusal(flag_checks(parse_args([String("m.wsgi")], seed), facts))
    var over = first_refusal(
        flag_checks(parse_args([String("m.wsgi"), String("--port"), String("8000")], seed), facts)
    )
    _ = setenv("M0_PORT", "70000", True)
    var high = first_refusal(flag_checks(parse_args([String("m.wsgi")], ServeOptions.from_env()), facts))
    _clear_env()
    var by_flag = first_refusal(
        flag_checks(parse_args([String("m.wsgi"), String("--port"), String("0")], ServeOptions()), facts)
    )
    assert_true(Bool(by_env), "M0_PORT=0 was served")
    assert_true(Bool(by_flag), "--port 0 was served")
    for refusal in [by_env.value().copy(), by_flag.value().copy()]:
        assert_equal(refusal.name, "port")
        assert_equal(refusal.code, EXIT_CONFIG)
        assert_equal(refusal.detail, "M0_PORT must be between 1 and 65535, got 0")
        assert_true("--port (M0_PORT)" in refusal.fix, refusal.fix)
    assert_false(Bool(over), "--port 8000 over M0_PORT=0 was refused")
    assert_true(Bool(high), "M0_PORT=70000 was served")
    assert_equal(high.value().detail, "M0_PORT must be between 1 and 65535, got 70000")


def test_a_listen_address_that_does_not_parse_is_refused() raises:
    """A listen address `parse_address` refuses, such as a host holding a
    `%` (an IPv6 zone), is the `address` check's 78, before the bind, so
    `--doctor` says what the server does: the server failed at the bind
    with 1 while the doctor said 0 (review record LF48).

    covers: M5
    """
    var facts = CheckFacts(False, False, True)
    var zoned = first_refusal(
        flag_checks(parse_args([String("m.wsgi"), String("--host"), String("fe80::1%en0")], ServeOptions()), facts)
    )
    assert_true(Bool(zoned), "--host fe80::1%en0 was served")
    assert_equal(zoned.value().name, "address")
    assert_equal(zoned.value().code, EXIT_CONFIG)
    assert_true("cannot listen on [fe80::1%en0]:8000: " in zoned.value().detail, zoned.value().detail)
    assert_true("'%'" in zoned.value().detail, zoned.value().detail)
    assert_true("--host (M0_HOST)" in zoned.value().fix, zoned.value().fix)
    for host in [String("::1"), String("::"), String("0.0.0.0"), String("localhost")]:
        assert_false(
            Bool(first_refusal(flag_checks(parse_args([String("m.wsgi"), String("--host"), host], ServeOptions()), facts))),
            host + " was refused",
        )


def test_format_size_is_what_parse_size_reads_back() raises:
    assert_equal(format_size(4 * 1024 * 1024), "4m")
    assert_equal(format_size(1024), "1k")
    assert_equal(format_size(1536), "1536")
    assert_equal(format_size(2 * 1024 * 1024 * 1024), "2g")
    assert_equal(format_size(0), "0")
    for n in [1, 1024, 1536, 4 * 1024 * 1024, 3 * 1024 * 1024 * 1024]:
        assert_equal(parse_size(format_size(n)), n)


def test_server_config_names_the_knobs_in_its_notices() raises:
    """The notices the loop prints on its first 413 and its first body
    timeout name the effective limit and both of its knobs."""
    _clear_env()
    var sc = _parse([String("m.wsgi")]).server_config(AppConfig())
    assert_true("--max-body (4m)" in sc.body_size_notice, sc.body_size_notice)
    assert_true("M0_MAX_BODY" in sc.body_size_notice)
    assert_true("413" in sc.body_size_notice)
    assert_true("--body-timeout (30s)" in sc.body_timeout_notice, sc.body_timeout_notice)
    assert_true("M0_BODY_TIMEOUT" in sc.body_timeout_notice)
    var given = _parse(
        [String("m.wsgi"), String("--max-body"), String("1536"),
         String("--body-timeout"), String("5")]
    ).server_config(AppConfig())
    assert_true("--max-body (1536)" in given.body_size_notice, given.body_size_notice)
    assert_true("--body-timeout (5s)" in given.body_timeout_notice)
    # The fork's own default prints nothing: the notice is the server's to
    # word, and an application on the bare `ServerConfig` names no flag.
    assert_equal(ServerConfig().body_size_notice, "")
    assert_equal(ServerConfig().body_timeout_notice, "")


def test_from_env_default_port_is_8000() raises:
    _clear_env()
    assert_equal(ServeOptions.from_env().port, DEFAULT_PORT)
    assert_equal(DEFAULT_PORT, 8000)


# --- usage -------------------------------------------------------------------


def test_doctor_needs_no_positional() raises:
    """`m0serve --doctor` alone is the "is this environment sane" call.

    It shares that exemption with --help and --version; without it the
    parser would demand a MODULE for the one invocation that deliberately
    names no application.
    """
    var opts = _parse([String("--doctor")])
    assert_true(opts.show_doctor)
    assert_equal(opts.module, "")


def test_doctor_takes_an_app_when_given_one() raises:
    var opts = _parse([String("--doctor"), String("myproject.wsgi")])
    assert_true(opts.show_doctor)
    assert_equal(opts.module, "myproject.wsgi")


def test_doctor_does_not_turn_on_metrics() raises:
    """Guards a trap the boolean dispatch used to hold.

    Its final `else` was `opts.metrics = True`, so any boolean flag added to
    `_is_bool` and forgotten in the dispatch silently enabled Prometheus
    metrics instead of doing its job. The else now raises; this is the test
    that would have caught it.
    """
    var opts = _parse([String("--doctor"), String("x.wsgi")])
    assert_true(opts.show_doctor)
    assert_false(opts.metrics)
    assert_false(opts.realtime)
    assert_false(opts.reload)
    assert_false(opts.access_log)


def test_every_boolean_flag_sets_only_itself() raises:
    """The same trap, from the other side: --metrics must still work, and
    must not set anything else."""
    var m = _parse([String("--metrics"), String("x.wsgi")])
    assert_true(m.metrics)
    assert_false(m.show_doctor)
    var r = _parse([String("--realtime"), String("x.wsgi")])
    assert_true(r.realtime)
    assert_false(r.metrics)
    assert_false(r.show_doctor)


def test_doctor_takes_no_value() raises:
    assert_true(_fails([String("--doctor=1"), String("x.wsgi")]))


def test_usage_mentions_every_flag() raises:
    var text = usage()
    for flag in [
        String("--host"), String("--port"), String("--workers"), String("--threads"), String("--app-dir"),
        String("--static"), String("--static-cache-control"), String("--static-header"),
        String("--access-log"),
        String("--max-body"), String("--max-keepalive-requests"), String("--metrics"), String("--realtime"),
        String("--body-timeout"), String("--replay-frames"), String("--max-connections"),
        String("--health-path"), String("--reload"), String("--reload-dir"),
        String("--protocol"), String("--blocking-threads"), String("--mount"),
        String("--help"), String("--version"), String("--doctor"),
        String("-h"), String("-V"), String("MODULE[:ATTR]"),
    ]:
        assert_true(flag in text, "usage() does not mention " + flag)


# --- the protocol flag -------------------------------------------------------


def test_protocol_defaults_to_auto() raises:
    var opts = _parse([String("x.wsgi")])
    assert_equal(opts.protocol, "auto")


def test_protocol_accepts_the_three_values() raises:
    for value in [String("auto"), String("wsgi"), String("asgi")]:
        var opts = _parse([String("x.wsgi"), String("--protocol"), value])
        assert_equal(opts.protocol, value)


def test_protocol_rejects_anything_else() raises:
    assert_true(_fails([String("x.wsgi"), String("--protocol"), String("http3")]))
    assert_true(_fails([String("x.wsgi"), String("--protocol"), String("")]))


def test_attribute_explicit_tracks_the_colon() raises:
    """Discovery may only run for a bare MODULE — an explicit `:ATTR` never
    falls back to conventions, even when it names the default attribute."""
    assert_false(_parse([String("myproject")]).attribute_explicit)
    assert_true(_parse([String("myproject:application")]).attribute_explicit)
    assert_true(_parse([String("myproject:app")]).attribute_explicit)


# --- zero-config topology ----------------------------------------------------


def test_zero_config_true_only_when_nothing_was_said() raises:
    assert_true(zero_config_topology(_parse([String("x.wsgi")])))


def test_any_topology_flag_disables_zero_config() raises:
    """Even at the default value: `--workers 1` is a choice."""
    assert_false(zero_config_topology(_parse([String("x.wsgi"), String("--workers"), String("1")])))
    assert_false(zero_config_topology(_parse([String("x.wsgi"), String("--threads"), String("1")])))
    assert_false(zero_config_topology(_parse([String("x.wsgi"), String("--blocking-threads"), String("0")])))


def test_env_topology_disables_zero_config() raises:
    """An `M0_*` topology variable counts as explicit, through `from_env`."""
    _ = setenv("M0_BLOCKING_THREADS", "0", True)
    var opts = parse_args([String("x.wsgi")], ServeOptions.from_env())
    _ = setenv("M0_BLOCKING_THREADS", "", True)
    assert_false(zero_config_topology(opts))
    assert_equal(opts.blocking_threads, 0)


def test_non_topology_flags_keep_zero_config() raises:
    var opts = _parse([String("x.wsgi"), String("--port"), String("9000"), String("--access-log")])
    assert_true(zero_config_topology(opts))


def test_default_blocking_threads_floor_and_cap() raises:
    assert_equal(default_blocking_threads(0), 1)
    assert_equal(default_blocking_threads(-3), 1)
    assert_equal(default_blocking_threads(1), 1)
    assert_equal(default_blocking_threads(4), 4)
    assert_equal(default_blocking_threads(8), MAX_AUTO_BLOCKING_THREADS)
    assert_equal(default_blocking_threads(128), MAX_AUTO_BLOCKING_THREADS)


def test_resolve_blocking_threads_zero_config_picks_a_pool() raises:
    var opts = _parse([String("x.wsgi")])
    assert_equal(resolve_blocking_threads(opts, False, 4), 4)
    # ASGI gets NO pool: its zero-config concurrency is the asyncio
    # executor (`use_asgi_executor`), not handler threads.
    assert_equal(resolve_blocking_threads(opts, True, 4), 0)


def test_use_asgi_executor_truth_table() raises:
    var zero = _parse([String("x")])
    zero.blocking_threads = resolve_blocking_threads(zero, True, 4)
    assert_true(use_asgi_executor(zero, True))
    assert_false(use_asgi_executor(zero, False))
    # The escape hatch: an explicit pool keeps the buffered bridge.
    var pooled = _parse([String("x"), String("--blocking-threads"), String("3")])
    assert_false(use_asgi_executor(pooled, True))
    # An explicit zero still means the executor for ASGI — "no pool", not
    # "no concurrency".
    var bare = _parse([String("x"), String("--blocking-threads"), String("0")])
    assert_true(use_asgi_executor(bare, True))
    # Explicit workers compose: the executor runs per worker process.
    var workers = _parse([String("x"), String("--workers"), String("2")])
    assert_true(use_asgi_executor(workers, True))


def test_resolve_blocking_threads_explicit_wins() raises:
    var opts = _parse([String("x.wsgi"), String("--blocking-threads"), String("0")])
    assert_equal(resolve_blocking_threads(opts, False, 4), 0)
    var opts2 = _parse([String("x.wsgi"), String("--workers"), String("2")])
    assert_equal(resolve_blocking_threads(opts2, False, 4), 0)
    var opts3 = _parse([String("x.wsgi"), String("--blocking-threads"), String("3"), String("--realtime")])
    # An explicit pool with --realtime is refused later by m0serve, not
    # silently zeroed here: the resolver only decides DEFAULTS.
    assert_equal(resolve_blocking_threads(opts3, False, 4), 3)


def test_resolve_blocking_threads_realtime_gets_the_default_pool() raises:
    """An unmounted `--realtime` is a WSGI app and gets the zero-config
    pool; it used to answer 0, which put the Quickstart's every view on the
    loop. `--blocking-threads 0` is the explicit single loop (SPEC E20)."""
    var opts = _parse([String("x.wsgi"), String("--realtime")])
    assert_equal(resolve_blocking_threads(opts, False, 4), 4)
    var single = _parse(
        [String("x.wsgi"), String("--realtime"), String("--blocking-threads"), String("0")]
    )
    assert_equal(resolve_blocking_threads(single, False, 4), 0)
    # Explicit topology still turns the default off, realtime or not.
    var forked = _parse([String("x.wsgi"), String("--realtime"), String("--workers"), String("2")])
    assert_equal(resolve_blocking_threads(forked, False, 4), 0)


def test_loop_inversion_topology_is_the_shapes_serve_inverted_implements() raises:
    """The inversion runs on ONE thread and implements one shape: an
    unmounted ASGI application with no handler pool and no `--realtime`.
    Tested without the variable, which a portable unit test cannot set --
    `use_loop_inversion` is this AND `M0_INVERTED=1`."""
    var plain = _parse([String("x.asgi")])
    assert_true(loop_inversion_topology(plain, True, 0))
    # No executor: a WSGI app, or an ASGI app on the buffered pool path.
    assert_false(loop_inversion_topology(plain, False, 0))
    # A handler pool: those threads have no lane in the inverted shape.
    assert_false(loop_inversion_topology(plain, True, 3))
    # `--realtime` is the single-loop hold machinery, not this.
    var rt = _parse([String("x.asgi"), String("--realtime")])
    assert_false(loop_inversion_topology(rt, True, 0))
    # Mounted: lanes and per-mount executors, which serve_inverted has not.
    var mounted = _parse([String("--mount"), String("/a=x.asgi")])
    assert_false(loop_inversion_topology(mounted, True, 0))


def test_effective_cpus_is_at_least_one() raises:
    assert_true(effective_cpus() >= 1)


def test_usable_cpus_is_at_least_one_and_never_exceeds_online() raises:
    """The process's own budget: at least 1, and never more than the machine.

    Both bounds hold on an unconstrained host (where it EQUALS the online
    count) and in a container (where it is smaller); the parsers below are
    what test the constrained readings, since a test process cannot pin
    itself and still be portable.
    """
    assert_true(usable_cpus() >= 1)
    assert_true(usable_cpus() <= effective_cpus())


def test_clamp_cpus_takes_whichever_bound_binds() raises:
    """The composition, which no in-process test could otherwise reach:
    a test cannot pin itself and stay portable, so the clamp is exercised
    here with the readings the container produced on 2026-09-08."""
    # Unconstrained: both mechanisms silent, the machine is the answer.
    assert_equal(clamp_cpus(8, 0, 0), 8)
    # taskset -c 0 on the 8-vCPU box: affinity binds.
    assert_equal(clamp_cpus(8, 1, 0), 1)
    # docker run --cpus 1: affinity is untouched, quota binds.
    assert_equal(clamp_cpus(8, 8, 1), 1)
    # Both present: the smaller wins, in either order.
    assert_equal(clamp_cpus(8, 4, 2), 2)
    assert_equal(clamp_cpus(8, 2, 4), 2)
    # A "limit" above the machine is not a limit.
    assert_equal(clamp_cpus(4, 16, 32), 4)
    # Never below one, whatever arrives.
    assert_equal(clamp_cpus(0, 0, 0), 1)
    assert_equal(clamp_cpus(1, 1, 1), 1)


def test_parse_cpus_allowed_counts_the_mask() raises:
    # The real shape of /proc/self/status, abbreviated: the mask line is
    # picked and `Cpus_allowed_list` beside it is not.
    var eight = String(
        "Name:\tm0serve\nCpus_allowed:\tff\nCpus_allowed_list:\t0-7\n"
    )
    assert_equal(parse_cpus_allowed(eight), 8)
    var one = String("Cpus_allowed:\t01\nCpus_allowed_list:\t0\n")
    assert_equal(parse_cpus_allowed(one), 1)
    # 32-bit groups, most significant first: the commas carry no count.
    assert_equal(parse_cpus_allowed(String("Cpus_allowed:\tffffffff,ffffffff\n")), 64)
    assert_equal(parse_cpus_allowed(String("Cpus_allowed:\t00000000,00000003\n")), 2)
    # Absent, and empty: no answer rather than a wrong one.
    assert_equal(parse_cpus_allowed(String("Name:\tm0serve\n")), 0)
    assert_equal(parse_cpus_allowed(String("")), 0)


def test_parse_cgroup_cpu_max_reads_quota_over_period() raises:
    # `docker run --cpus 1`, measured 2026-09-08.
    assert_equal(parse_cgroup_cpu_max(String("100000 100000\n")), 1)
    assert_equal(parse_cgroup_cpu_max(String("200000 100000\n")), 2)
    # Fractional rounds UP: 1.5 CPUs may run 2 runnable threads at once.
    assert_equal(parse_cgroup_cpu_max(String("150000 100000\n")), 2)
    assert_equal(parse_cgroup_cpu_max(String("50000 100000\n")), 1)
    # v2 spells unlimited `max`, which is not a limit.
    assert_equal(parse_cgroup_cpu_max(String("max 100000\n")), 0)
    # Nothing to read, and nothing parseable: 0, never a raise.
    assert_equal(parse_cgroup_cpu_max(String("")), 0)
    assert_equal(parse_cgroup_cpu_max(String("garbage\n")), 0)
    assert_equal(parse_cgroup_cpu_max(String("abc def\n")), 0)


def test_parse_cgroup_v1_quota_spells_unlimited_minus_one() raises:
    assert_equal(parse_cgroup_v1_quota(String("100000"), String("100000")), 1)
    assert_equal(parse_cgroup_v1_quota(String("250000"), String("100000")), 3)
    # v1's unlimited, and a zero period, are both "no limit expressed".
    assert_equal(parse_cgroup_v1_quota(String("-1"), String("100000")), 0)
    assert_equal(parse_cgroup_v1_quota(String("100000"), String("0")), 0)
    assert_equal(parse_cgroup_v1_quota(String(""), String("")), 0)


# --- discovery ---------------------------------------------------------------


def test_discovery_specs_order_and_shape() raises:
    var specs = discovery_specs(String("myproject"))
    assert_equal(len(specs), 5)
    assert_equal(specs[0], "myproject:application")
    assert_equal(specs[1], "myproject.asgi:application")
    assert_equal(specs[2], "myproject.wsgi:application")
    assert_equal(specs[3], "myproject:app")
    assert_equal(specs[4], "myproject.main:app")


def test_discovery_specs_all_parse() raises:
    """Every convention the list emits must survive `parse_app_spec`."""
    var specs = discovery_specs(String("m"))
    for i in range(len(specs)):
        var pair = parse_app_spec(specs[i])
        assert_true(pair[0].byte_length() > 0)
        assert_true(pair[1].byte_length() > 0)


def test_version_is_a_dotted_triple() raises:
    var parts = M0SERVE_VERSION.split(".")
    assert_equal(len(parts), 3)


def test_mount_parses_prefix_and_spec() raises:
    var opts = _parse([String("--mount"), String("/app=main:app")])
    assert_equal(len(opts.mount_prefixes), 1)
    assert_equal(opts.mount_prefixes[0], String("/app"))
    assert_equal(opts.mount_modules[0], String("main"))
    assert_equal(opts.mount_attributes[0], String("app"))
    assert_true(opts.mount_explicit[0])


def test_mount_bare_module_keeps_discovery() raises:
    """A mount without `:ATTR` falls back exactly as a positional spec does."""
    var opts = _parse([String("--mount=/app=djangoproj")])
    assert_equal(opts.mount_modules[0], String("djangoproj"))
    assert_equal(opts.mount_attributes[0], String("application"))
    assert_false(opts.mount_explicit[0])


def test_mount_root_prefix_is_empty_string() raises:
    """`/` is stored as '', which is SCRIPT_NAME and root_path for an app at
    the root -- so the matcher and both protocols see one shape."""
    var opts = _parse([String("--mount"), String("/=djangoproj.wsgi")])
    assert_equal(len(opts.mount_prefixes), 1)
    assert_equal(opts.mount_prefixes[0], String(""))


def test_mount_strips_trailing_slash() raises:
    var opts = _parse([String("--mount"), String("/app/=main:app")])
    assert_equal(opts.mount_prefixes[0], String("/app"))


def test_mount_is_repeatable() raises:
    var opts = _parse(
        [
            String("--mount"),
            String("/=djangoproj.wsgi"),
            String("--mount"),
            String("/app=main:app"),
        ]
    )
    assert_equal(len(opts.mount_prefixes), 2)
    assert_equal(opts.mount_prefixes[0], String(""))
    assert_equal(opts.mount_prefixes[1], String("/app"))


def test_mount_prefix_must_be_absolute() raises:
    var failed = False
    try:
        _ = _parse([String("--mount"), String("app=main:app")])
    except:
        failed = True
    assert_true(failed)


def test_mount_needs_a_spec() raises:
    var failed = False
    try:
        _ = _parse([String("--mount"), String("/app")])
    except:
        failed = True
    assert_true(failed)


def test_mount_refuses_a_duplicate_prefix() raises:
    """Two apps on one prefix is a typo with no defensible reading; '/app/'
    and '/app' are the same mount after normalisation."""
    var failed = False
    try:
        _ = _parse(
            [
                String("--mount"),
                String("/app=main:app"),
                String("--mount"),
                String("/app/=other:app"),
            ]
        )
    except:
        failed = True
    assert_true(failed)


def test_mount_and_positional_are_exclusive() raises:
    var failed = False
    try:
        _ = _parse([String("--mount"), String("/app=main:app"), String("djangoproj.wsgi")])
    except:
        failed = True
    assert_true(failed)


def test_mount_alone_satisfies_the_missing_spec_rule() raises:
    """--mount IS the application spec, so no positional is required."""
    var opts = _parse([String("--mount"), String("/app=main:app")])
    assert_equal(opts.module, String(""))
    assert_equal(len(opts.mount_prefixes), 1)


def test_no_mounts_and_no_positional_still_fails() raises:
    var failed = False
    try:
        _ = _parse([String("--port"), String("8080")])
    except:
        failed = True
    assert_true(failed)


def test_match_mount_longest_prefix_wins() raises:
    var prefixes = _prefixes(String(""), String("/app"))
    assert_equal(match_mount(prefixes, String("/app/page")), 1)
    assert_equal(match_mount(prefixes, String("/app")), 1)
    assert_equal(match_mount(prefixes, String("/admin")), 0)
    assert_equal(match_mount(prefixes, String("/")), 0)


def test_match_mount_respects_segment_boundaries() raises:
    """The bug this exists to prevent: /app must not swallow /application."""
    var prefixes = _prefixes(String("/app"))
    assert_equal(match_mount(prefixes, String("/application")), -1)
    assert_equal(match_mount(prefixes, String("/app")), 0)
    assert_equal(match_mount(prefixes, String("/app/")), 0)


def test_match_mount_reports_a_miss() raises:
    var prefixes = _prefixes(String("/app"), String("/api"))
    assert_equal(match_mount(prefixes, String("/other")), -1)


def test_match_mount_order_does_not_matter() raises:
    """Longest-wins must not degrade into first-wins when the deeper mount
    is declared first."""
    var prefixes = _prefixes(String("/app"), String(""))
    assert_equal(match_mount(prefixes, String("/app/x")), 0)
    assert_equal(match_mount(prefixes, String("/elsewhere")), 1)


def test_mounted_executor_follows_detected_asgi_mounts() raises:
    """A mounted server runs executors exactly when detection found ASGI
    mounts (`asgi_mounts`, written by m0serve's resolve pass) — one per
    lane. Before detection the list is empty and no executor runs, which
    is also why `is_asgi` alone must not decide: for a mounted server it
    answers a different question."""
    var opts = _parse([String("--mount"), String("/app=main:app")])
    opts.blocking_threads = 0
    assert_false(use_asgi_executor(opts, True))
    opts.asgi_mounts.append(0)
    assert_true(use_asgi_executor(opts, True))


def test_mounted_executor_allows_several_asgi_mounts() raises:
    var opts = _parse(
        [
            String("--mount"),
            String("/a=main:app"),
            String("--mount"),
            String("/b=other:app"),
        ]
    )
    opts.blocking_threads = 0
    opts.asgi_mounts.append(0)
    opts.asgi_mounts.append(1)
    assert_true(use_asgi_executor(opts, True))


def test_unmounted_asgi_still_takes_the_executor() raises:
    var opts = _parse([String("main:app")])
    opts.blocking_threads = 0
    assert_true(use_asgi_executor(opts, True))


def _mounts(specs: List[String]) raises -> ServeOptions:
    """`--mount` once per spec, in order: `/a=x.wsgi`, `/native=mojo`."""
    var args = List[String]()
    for i in range(len(specs)):
        args.append(String("--mount"))
        args.append(specs[i])
    return _parse(args)


def test_resolve_blocking_threads_never_deals_fewer_threads_than_mounts() raises:
    """Each thread parks on ONE lane, so a zero-config pool smaller than its
    lane count left a mount with no thread: two WSGI mounts on one core, or
    ten on an eight-core host where the default caps at eight."""
    var two = _mounts([String("/a=x.wsgi"), String("/b=y.wsgi")])
    assert_equal(resolve_blocking_threads(two, False, 1), 2)
    assert_equal(resolve_blocking_threads(two, False, 4), 4)
    var specs = List[String]()
    for i in range(10):
        specs.append("/m" + String(i) + "=x.wsgi")
    var ten = _mounts(specs)
    assert_equal(resolve_blocking_threads(ten, False, 8), 10)


def test_resolve_blocking_threads_gives_a_mojo_mount_beside_asgi_its_threads() raises:
    """An ASGI mount beside a Mojo one answered 0 here, which started
    `MojoPool(0)`: the ASGI mount served and every request to the Mojo mount
    hung. The Mojo mount's threads are sized by this same number."""
    var opts = _mounts([String("/=main:app"), String("/native=mojo")])
    opts.asgi_mounts.append(0)
    assert_equal(resolve_blocking_threads(opts, True, 4), 4)
    var holds = _mounts(
        [String("/=main:app"), String("/a=hold"), String("/b=hold")]
    )
    holds.asgi_mounts.append(0)
    assert_equal(resolve_blocking_threads(holds, True, 1), 2)
    # Nothing that needs a thread: ASGI mounts alone still get no pool.
    var asgi = _mounts([String("/=main:app"), String("/b=other:app")])
    asgi.asgi_mounts.append(0)
    asgi.asgi_mounts.append(1)
    assert_equal(resolve_blocking_threads(asgi, True, 4), 0)


def test_explicit_topology_still_wins_over_the_mount_count() raises:
    """The resolver decides DEFAULTS; an explicit value too small for the
    mounts is refused by m0serve, never silently raised here."""
    var args = List[String]()
    args.append(String("--mount"))
    args.append(String("/a=x.wsgi"))
    args.append(String("--mount"))
    args.append(String("/b=y.wsgi"))
    args.append(String("--blocking-threads"))
    args.append(String("1"))
    assert_equal(resolve_blocking_threads(_parse(args), False, 4), 1)


def _with(var args: List[String], flag: String, value: String) raises -> ServeOptions:
    args.append(flag)
    args.append(value)
    return _parse(args)


def test_pool_is_default_for_mount_sets_that_cannot_run_inline() raises:
    """`--workers N` turns the zero-config pool off to keep the inline shape
    reachable. A compiled mount, or an ASGI mount beside a WSGI one, has no
    inline shape, so there the pool stays the server's to size -- while
    `--blocking-threads` itself is still taken at its word."""
    var native = List[String]()
    native.append(String("--mount"))
    native.append(String("/=x.wsgi"))
    native.append(String("--mount"))
    native.append(String("/native=mojo"))
    var prefork = _with(native.copy(), String("--workers"), String("2"))
    assert_true(mounts_need_threads(prefork))
    assert_true(pool_is_default(prefork))
    assert_equal(resolve_blocking_threads(prefork, False, 4), 4)
    var explicit = _with(native.copy(), String("--blocking-threads"), String("0"))
    assert_false(pool_is_default(explicit))
    assert_equal(resolve_blocking_threads(explicit, False, 4), 0)

    # Two WSGI mounts keep the inline shape, so --workers still means no pool.
    var sync = List[String]()
    sync.append(String("--mount"))
    sync.append(String("/a=x.wsgi"))
    sync.append(String("--mount"))
    sync.append(String("/b=y.wsgi"))
    var inline = _with(sync.copy(), String("--workers"), String("2"))
    assert_false(mounts_need_threads(inline))
    assert_false(pool_is_default(inline))
    assert_equal(resolve_blocking_threads(inline, False, 4), 0)

    # An ASGI mount beside a WSGI one is decided after detection.
    var mixed = _with(sync.copy(), String("--workers"), String("2"))
    mixed.asgi_mounts.append(1)
    assert_true(mounts_need_threads(mixed))
    assert_equal(resolve_blocking_threads(mixed, True, 4), 4)
    # ASGI mounts alone need no threads: the executor serves them.
    var asgi = _with(sync.copy(), String("--workers"), String("2"))
    asgi.asgi_mounts.append(0)
    asgi.asgi_mounts.append(1)
    assert_false(mounts_need_threads(asgi))
    assert_equal(resolve_blocking_threads(asgi, True, 4), 0)

    # Unmounted, --workers keeps its meaning entirely.
    var plain = _parse([String("x.wsgi"), String("--workers"), String("2")])
    assert_false(pool_is_default(plain))


def test_compiled_mount_threads_needed_is_the_larger_kind() raises:
    """One `MojoPool` per kind, each dealt over its own lanes."""
    assert_equal(compiled_mount_threads_needed(_mounts([String("/=x.wsgi")])), 0)
    var mixed = _mounts(
        [
            String("/=x.wsgi"),
            String("/n=mojo"),
            String("/s=hold"),
            String("/t=hold"),
        ]
    )
    assert_equal(compiled_mount_threads_needed(mixed), 2)


def test_wsgi_lanes_unserved_only_on_the_offloaded_loop() raises:
    """Inline, the loop's handler answers every WSGI mount itself and zero
    threads is fine; on the offloaded loop -- an ASGI mount or a pool -- a
    WSGI lane without a thread never answers."""
    var unmounted = _parse([String("x.wsgi")])
    assert_equal(wsgi_lanes_unserved(unmounted, False, 0), 0)
    var two = _mounts([String("/a=x.wsgi"), String("/b=y.wsgi")])
    assert_equal(wsgi_lanes_unserved(two, False, 0), 0)
    assert_equal(wsgi_lanes_unserved(two, False, 1), 1)
    assert_equal(wsgi_lanes_unserved(two, False, 2), 0)
    # Beside an ASGI mount the loop always offloads, pool or not.
    var mixed = _mounts([String("/=x.wsgi"), String("/live=main:app")])
    mixed.asgi_mounts.append(1)
    assert_equal(wsgi_lanes_unserved(mixed, True, 0), 1)
    assert_equal(wsgi_lanes_unserved(mixed, True, 1), 0)
    # A compiled lane is not a WSGI lane and is not counted.
    var native = _mounts([String("/=x.wsgi"), String("/n=mojo")])
    assert_equal(wsgi_lanes_unserved(native, False, 1), 0)
    # No WSGI mount at all: nothing to leave unserved.
    var asgi = _mounts([String("/=main:app")])
    asgi.asgi_mounts.append(0)
    assert_equal(wsgi_lanes_unserved(asgi, True, 0), 0)


def test_served_names_every_mount() raises:
    var opts = _parse(
        [
            String("--mount"),
            String("/=djangoproj.wsgi"),
            String("--mount"),
            String("/app=main:app"),
        ]
    )
    assert_equal(
        opts.served(),
        String("/=djangoproj.wsgi:application,/app=main:app"),
    )


def test_served_falls_back_to_the_positional_spec() raises:
    var opts = _parse([String("djangoproj.wsgi")])
    assert_equal(opts.served(), String("djangoproj.wsgi:application"))


def test_parallel_runtime_forked_truth_table() raises:
    """The m0serve refusal of a forked worker beside MAX's parallel
    runtime, with the fact supplied by hand (SPEC E33): linked, and a
    supervisor that forks -- `--workers` above 1 or `--reload` -- and no
    `--spawn-workers`. A binary that links nothing hands in False and
    every shape passes."""
    var opts = _seed()
    # One process serves it, linked or not.
    assert_false(parallel_runtime_forked(opts, True))
    assert_false(parallel_runtime_forked(opts, False))
    # Two forked workers: refused only where the runtime is in the image.
    opts.workers = 2
    assert_true(parallel_runtime_forked(opts, True))
    assert_false(parallel_runtime_forked(opts, False))
    # Spawned workers exec and start the runtime fresh.
    opts.spawn_workers = True
    assert_false(parallel_runtime_forked(opts, True))
    # --reload supervises even one worker, forked; spawn is its escape too.
    opts.spawn_workers = False
    opts.workers = 1
    opts.reload = True
    assert_true(parallel_runtime_forked(opts, True))
    assert_false(parallel_runtime_forked(opts, False))
    opts.spawn_workers = True
    assert_false(parallel_runtime_forked(opts, True))


def test_supervised_is_workers_above_one_or_reload() raises:
    """The ONE spelling `main` forks on and every forked-child rule asks.
    `--reload` supervises even one worker (and the child `--threads` runs
    in); `--spawn-workers` is still supervised, and forks without exec only
    when it is not given."""
    var opts = _seed()
    assert_false(supervised(opts))
    assert_false(forks_without_exec(opts))
    opts.workers = 2
    assert_true(supervised(opts))
    assert_true(forks_without_exec(opts))
    opts.spawn_workers = True
    assert_true(supervised(opts))
    assert_false(forks_without_exec(opts))
    opts = _seed()
    opts.reload = True
    assert_true(supervised(opts))
    assert_true(forks_without_exec(opts))
    opts.threads = 4
    assert_true(supervised(opts))
    opts = _seed()
    opts.threads = 4
    assert_false(supervised(opts))
    # Without a supervisor the flag has nothing to exec.
    opts.spawn_workers = True
    assert_false(forks_without_exec(opts))


def test_pg_listen_forked_truth_table() raises:
    """On macOS, `--pg-listen` and a worker forked without exec -- `--reload`
    at one worker included, which `workers > 1` alone let through. Linux is
    never refused, so the platform is a parameter and both answers are
    pinned on either."""
    var opts = _seed()
    opts.workers = 2
    assert_false(pg_listen_forked(opts, True))
    opts.pg_listen = String("postgres://db/x")
    assert_true(pg_listen_forked(opts, True))
    assert_false(pg_listen_forked(opts, False))
    opts.spawn_workers = True
    assert_false(pg_listen_forked(opts, True))
    opts.spawn_workers = False
    opts.workers = 1
    assert_false(pg_listen_forked(opts, True))
    opts.reload = True
    assert_true(pg_listen_forked(opts, True))
    assert_false(pg_listen_forked(opts, False))


def test_pool_thread_count_starts_no_pool_for_a_mount_set_without_wsgi() raises:
    """The guard `_serve_offloaded` had and the threaded loop did not: a
    mount set with no WSGI mount starts NO WSGI pool, whatever the count and
    whether or not an executor runs -- its threads would be dealt lane -1,
    which is lane 0, the first mount's, and take jobs for an application
    they cannot run. One function now deals both modes."""
    var asgi_only = _parse([String("--mount"), String("/feed=feed.asgi")])
    asgi_only.asgi_mounts.append(0)
    assert_equal(pool_thread_count(asgi_only, True, 4), 0)
    assert_equal(pool_thread_count(asgi_only, False, 4), 0)
    var mojo_asgi = _parse([
        String("--mount"), String("/n=mojo"), String("--mount"), String("/feed=feed.asgi"),
    ])
    mojo_asgi.asgi_mounts.append(1)
    assert_equal(pool_thread_count(mojo_asgi, True, 4), 0)
    assert_equal(pool_thread_count(mojo_asgi, False, 4), 0)
    # A WSGI mount gets the count, beside an executor or not.
    var mixed = _parse([
        String("--mount"), String("/=app.wsgi"), String("--mount"), String("/feed=feed.asgi"),
    ])
    mixed.asgi_mounts.append(1)
    assert_equal(pool_thread_count(mixed, True, 4), 4)
    assert_equal(pool_thread_count(mixed, False, 4), 4)
    # Unmounted: the executor takes the lane, or the pool gets the count.
    var plain = _parse([String("app.wsgi")])
    assert_equal(pool_thread_count(plain, True, 4), 0)
    assert_equal(pool_thread_count(plain, False, 4), 4)
    assert_equal(pool_thread_count(plain, False, 0), 0)


def test_serves_offloaded_is_an_executor_a_pool_or_an_asgi_lane() raises:
    """The one answer both modes branch on: prefork's `main` asked it with a
    mounted mix, the threaded loop with its ASGI lanes."""
    var plain = _parse([String("app.wsgi")])
    assert_false(serves_offloaded(plain, False, 0))
    assert_true(serves_offloaded(plain, False, 2))
    assert_true(serves_offloaded(plain, True, 0))
    var mixed = _parse([
        String("--mount"), String("/=app.wsgi"), String("--mount"), String("/feed=feed.asgi"),
    ])
    assert_false(serves_offloaded(mixed, False, 0))
    mixed.asgi_mounts.append(1)
    assert_true(serves_offloaded(mixed, False, 0))


# --- the replay journal's depth (SPEC I33) ----------------------------------


def test_replay_frames_defaults_to_the_datastar_depth() raises:
    assert_equal(_parse([String("m.wsgi")]).replay_frames, DEFAULT_REPLAY_FRAMES)
    assert_equal(DEFAULT_REPLAY_FRAMES, 64)


def test_replay_frames_is_a_whole_number_and_zero_is_none() raises:
    assert_equal(_parse([String("m.wsgi"), String("--replay-frames"), String("0")]).replay_frames, 0)
    assert_equal(_parse([String("m.wsgi"), String("--replay-frames"), String("500")]).replay_frames, 500)
    assert_true(_fails([String("m.wsgi"), String("--replay-frames"), String("-1")]))
    assert_true(_fails([String("m.wsgi"), String("--replay-frames"), String("many")]))
    assert_true(_fails([String("m.wsgi"), String("--replay-frames")]))
    try:
        _ = _parse([String("m.wsgi"), String("--replay-frames"), String("many")])
        assert_true(False, "junk was accepted")
    except e:
        assert_true("--replay-frames" in String(e), String(e))
        assert_true("'many'" in String(e), String(e))


def test_from_env_reads_replay_frames_and_the_flag_wins() raises:
    _clear_env()
    _ = setenv("M0_REPLAY_FRAMES", "8", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.replay_frames, 8)
    assert_equal(len(seed.env_ignored), 0)
    var opts = parse_args(
        [String("m.wsgi"), String("--replay-frames"), String("3")], seed
    )
    assert_equal(opts.replay_frames, 3)
    _clear_env()


def test_from_env_ignores_an_unreadable_replay_depth_and_says_so() raises:
    _clear_env()
    _ = setenv("M0_REPLAY_FRAMES", "lots", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.replay_frames, DEFAULT_REPLAY_FRAMES)
    assert_equal(len(seed.env_ignored), 1)
    assert_equal(
        seed.env_ignored[0],
        "ignoring M0_REPLAY_FRAMES='lots', not a whole number of frames; using 64",
    )
    _clear_env()


def test_from_env_reads_the_executors_in_flight_bound() raises:
    """L43: `M0_EXECUTOR_INFLIGHT` is what a lone executor's loop takes,
    never past its connections; a mount set keeps 256, and with no
    executor there is no bound to report."""
    _clear_env()
    var plain = ServeOptions.from_env()
    assert_equal(plain.executor_inflight, -1)
    assert_equal(plain.executor_inflight_for(True, 1024), 1024)
    assert_equal(plain.executor_inflight_for(True, 300), 300)
    assert_equal(plain.executor_inflight_for(False, 1024), 0)
    _ = setenv("M0_EXECUTOR_INFLIGHT", "256", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.executor_inflight, 256)
    assert_equal(len(seed.env_ignored), 0)
    assert_equal(seed.executor_inflight_for(True, 1024), 256)
    _ = setenv("M0_EXECUTOR_INFLIGHT", "4096", True)
    var high = ServeOptions.from_env()
    assert_equal(high.executor_inflight_for(True, 300), 300)
    assert_equal(high.executor_inflight_for(True, 8192), 4096)
    var mounted = parse_args(
        [String("--mount"), String("/a=m.asgi")], high
    )
    assert_equal(mounted.executor_inflight_for(True, 8192), 256)
    _clear_env()


def test_from_env_names_an_unreadable_executor_bound_and_keeps_the_default() raises:
    """A value that is not a whole number of requests, 0 included, is said
    on stderr and the default kept: it used to be passed over silently."""
    for raw in [String("zero"), String("0"), String("-3")]:
        _clear_env()
        _ = setenv("M0_EXECUTOR_INFLIGHT", raw, True)
        var seed = ServeOptions.from_env()
        assert_equal(seed.executor_inflight, -1)
        assert_equal(len(seed.env_ignored), 1)
        assert_equal(
            seed.env_ignored[0],
            "ignoring M0_EXECUTOR_INFLIGHT='" + raw
            + "', not a whole number of requests, 1 or more; using as many"
            " as a loop's connections, up to 1024",
        )
    _clear_env()


def test_the_full_loop_notice_says_what_the_loop_takes_back() raises:
    """The line a loop prints the first time every slot is in use (SPEC
    C23) says what it then does under this configuration: with
    `--idle-timeout 0` it takes back only a head still arriving, under
    `M0_RECLAIM=0` nothing, and with both timeouts off nothing. The review
    of 2026-11-02 found it saying an idle connection "is closed to admit
    the next" under `M0_RECLAIM=0`, where every new connection was being
    refused.

    covers: C23
    """
    _clear_env()
    var tail = String(
        "; raise --max-connections or M0_MAX_CONNECTIONS, or serve more"
        " loops (--workers, --threads)"
    )
    var no_idle = _parse([
        String("m.wsgi"), String("--max-connections"), String("64"),
        String("--idle-timeout"), String("0"),
    ]).server_config(AppConfig())
    assert_equal(
        no_idle.slots_full_notice,
        "m0serve: all 64 of a loop's connections were in use: one still"
        " sending its request after a second is closed to admit the next,"
        " and a connection is refused only when none is" + tail,
    )
    _ = setenv("M0_RECLAIM", "0", True)
    var off = _parse([String("m.wsgi"), String("--max-connections"), String("64")])
    var off_sc = off.server_config(AppConfig())
    _clear_env()
    assert_equal(
        off_sc.slots_full_notice,
        "m0serve: all 64 of a loop's connections were in use: M0_RECLAIM=0"
        " takes none back, so each new connection is refused until one"
        " closes" + tail,
    )
    var neither = ServerConfig()
    neither.max_connections = 64
    neither.idle_timeout = 0
    neither.header_read_timeout = 0
    assert_equal(
        slots_full_notice(neither, True),
        "m0serve: all 64 of a loop's connections were in use: with the idle"
        " and header timeouts off none is taken back, so each new connection"
        " is refused until one closes" + tail,
    )


def test_max_connections_is_a_count_of_one_or_more_and_reaches_the_loop() raises:
    """`--max-connections` (SPEC C20): unset (-1) leaves `ServerConfig`'s
    1024, which `loop_connections` reports for the handler's tables too; a
    count reaches `max_connections`, and the notice the loop prints on its
    first refused stream names the flag, the variable and the reserve. 0,
    a negative and junk are usage errors; the ceiling is `flag_checks`'.

    covers: C20
    """
    _clear_env()
    var unset = _parse([String("m.wsgi")])
    assert_equal(unset.max_connections, -1)
    assert_equal(unset.loop_connections(), 1024)
    assert_equal(unset.server_config(AppConfig()).max_connections, 1024)
    var set = _parse([String("m.wsgi"), String("--max-connections"), String("4096")])
    assert_equal(set.loop_connections(), 4096)
    var sc = set.server_config(AppConfig())
    assert_equal(sc.max_connections, 4096)
    assert_equal(
        sc.stream_cap_notice,
        "m0serve: a stream was answered 503: streams held 4080 of this"
        " loop's 4096 connections, and the last 16 are kept for requests;"
        " raise --max-connections or M0_MAX_CONNECTIONS, or serve more"
        " loops (--workers, --threads)",
    )
    assert_equal(
        sc.slots_full_notice,
        "m0serve: all 4096 of a loop's connections were in use: one idle"
        " between requests for a second, or one still sending its request"
        " after a second, is closed to admit the next, and a connection is"
        " refused only when none is; raise --max-connections or"
        " M0_MAX_CONNECTIONS, or serve more loops (--workers, --threads)",
    )
    for bad in [String("0"), String("-1"), String("many"), String("")]:
        assert_true(
            _fails([String("m.wsgi"), String("--max-connections"), bad]),
            "--max-connections accepted '" + bad + "'",
        )
    try:
        _ = _parse([String("m.wsgi"), String("--max-connections"), String("0")])
        assert_true(False, "0 was accepted")
    except e:
        assert_true("--max-connections" in String(e), String(e))


def test_from_env_reads_max_connections_and_the_flag_wins() raises:
    _clear_env()
    _ = setenv("M0_MAX_CONNECTIONS", "2048", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.max_connections, 2048)
    assert_equal(len(seed.env_ignored), 0)
    var opts = parse_args(
        [String("m.wsgi"), String("--max-connections"), String("64")], seed
    )
    assert_equal(opts.max_connections, 64)
    _ = setenv("M0_MAX_CONNECTIONS", "lots", True)
    var junk = ServeOptions.from_env()
    assert_equal(junk.max_connections, -1)
    assert_equal(
        junk.env_ignored[0],
        "ignoring M0_MAX_CONNECTIONS='lots', not a whole number of"
        " connections; using 1024",
    )
    _clear_env()


def test_the_queue_timeout_is_off_unless_one_is_asked_for() raises:
    """`--queue-timeout` and `M0_QUEUE_TIMEOUT` (SPEC E49): unset, a
    request waits for a handler thread as long as it takes; milliseconds
    from 10 to 600000 reach the loop's config, the flag over the variable
    and 0 for never; anything else is a usage error on the command line
    and said and ignored in the environment. The notice names the setting
    and both of its times.

    covers: E49
    """
    _clear_env()
    var unset = _parse([String("m.wsgi")])
    assert_equal(unset.queue_timeout, 0)
    assert_equal(unset.server_config(AppConfig()).queue_timeout_ms, 0)
    var set = _parse([String("m.wsgi"), String("--queue-timeout"), String("1000")])
    var sc = set.server_config(AppConfig())
    assert_equal(sc.queue_timeout_ms, 1000)
    assert_true("under --queue-timeout 1000 (M0_QUEUE_TIMEOUT)" in sc.queue_shed_notice, sc.queue_shed_notice)
    assert_true("and 100 once a queue has stood" in sc.queue_shed_notice, sc.queue_shed_notice)
    for good in [String("0"), String("10"), String("600000")]:
        assert_equal(
            String(_parse([String("m.wsgi"), String("--queue-timeout"), good]).queue_timeout),
            good,
        )
    for bad in [String("9"), String("-1"), String("600001"), String("1s"), String("")]:
        assert_true(
            _fails([String("m.wsgi"), String("--queue-timeout"), bad]),
            "--queue-timeout accepted '" + bad + "'",
        )
    _ = setenv("M0_QUEUE_TIMEOUT", "750", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.queue_timeout, 750)
    assert_equal(len(seed.env_ignored), 0)
    assert_equal(
        parse_args([String("m.wsgi"), String("--queue-timeout"), String("0")], seed).queue_timeout,
        0,
    )
    _ = setenv("M0_QUEUE_TIMEOUT", "soon", True)
    var junk = ServeOptions.from_env()
    assert_equal(junk.queue_timeout, 0)
    assert_equal(
        junk.env_ignored[0],
        "ignoring M0_QUEUE_TIMEOUT='soon', not 0 or a whole number of"
        " milliseconds from 10 to 600000; using 0",
    )
    _clear_env()


def test_a_timed_pool_holds_a_job_for_every_connection() raises:
    """Handler threads take 256 jobs at once and a request past them runs
    on the loop. With a queue timeout the loop is what answers a request
    that waited too long, so none may run there: the pool holds as many as
    the loop has connections."""
    var pooled = _parse([String("m.wsgi"), String("--blocking-threads"), String("1")])
    assert_equal(pooled.pool_inflight(False, 1024), 256)
    assert_equal(pooled.pool_inflight(True, 1024), 1024)
    var timed = _parse([
        String("m.wsgi"), String("--blocking-threads"), String("1"),
        String("--queue-timeout"), String("500"),
    ])
    assert_equal(timed.pool_inflight(False, 1024), 1024)
    assert_equal(timed.pool_inflight(False, 5000), 5000)
    assert_equal(timed.pool_inflight(False, 64), 64)


def test_the_backlog_is_the_systems_unless_one_is_asked_for() raises:
    """`--backlog` and `M0_BACKLOG` (SPEC C28): unset, the listener asks
    for the platform's `SOMAXCONN` as it always did (C12); a count from 1
    to 65535 is what it asks for, the flag over the variable; anything
    else is a usage error on the command line and said and ignored in
    the environment.

    covers: C28
    """
    _clear_env()
    var unset = _parse([String("m.wsgi")])
    assert_equal(unset.backlog, -1)
    assert_equal(unset.listen_backlog(), SOMAXCONN)
    var set = _parse([String("m.wsgi"), String("--backlog"), String("128")])
    assert_equal(set.listen_backlog(), 128)
    assert_equal(_parse([String("m.wsgi"), String("--backlog"), String("65535")]).listen_backlog(), 65535)
    for bad in [String("0"), String("-1"), String("65536"), String("many"), String("")]:
        assert_true(
            _fails([String("m.wsgi"), String("--backlog"), bad]),
            "--backlog accepted '" + bad + "'",
        )
    _ = setenv("M0_BACKLOG", "512", True)
    var seed = ServeOptions.from_env()
    assert_equal(seed.listen_backlog(), 512)
    assert_equal(len(seed.env_ignored), 0)
    assert_equal(
        parse_args([String("m.wsgi"), String("--backlog"), String("64")], seed).listen_backlog(),
        64,
    )
    _ = setenv("M0_BACKLOG", "0", True)
    var junk = ServeOptions.from_env()
    assert_equal(junk.listen_backlog(), SOMAXCONN)
    assert_equal(
        junk.env_ignored[0],
        String(
            "ignoring M0_BACKLOG='0', not a whole number of connections from"
            " 1 to 65535; using ", SOMAXCONN,
        ),
    )
    _clear_env()


def test_the_thread_header_is_off_unless_the_environment_turns_it_on() raises:
    """`x-thread` (SPEC F26) is named on a response only under
    `M0_THREAD_HEADER=1` (or `true`); unset, `0` and junk leave it off, and
    junk is said once, as every switch the environment cannot read is.

    covers: F26
    """
    _clear_env()
    assert_false(ServeOptions.from_env().thread_header)
    for on in [String("1"), String("true")]:
        _ = setenv("M0_THREAD_HEADER", on, True)
        assert_true(ServeOptions.from_env().thread_header, on)
    _ = setenv("M0_THREAD_HEADER", "0", True)
    assert_false(ServeOptions.from_env().thread_header)
    _ = setenv("M0_THREAD_HEADER", "yes", True)
    var junk = ServeOptions.from_env()
    assert_false(junk.thread_header)
    assert_equal(len(junk.env_ignored), 1)
    assert_true("M0_THREAD_HEADER" in junk.env_ignored[0], junk.env_ignored[0])
    _clear_env()


def test_http2_is_off_unless_it_is_asked_for() raises:
    """`--http2`, or `M0_HTTP2=1` (or `true`), reaches the loop's config
    (SPEC A18); unset, `0` and junk leave it off, and junk is said once.

    covers: A18
    """
    _clear_env()
    var unset = _parse([String("m.wsgi")])
    assert_false(unset.http2)
    assert_false(unset.server_config(AppConfig()).http2)
    var asked = _parse([String("m.wsgi"), String("--http2")])
    assert_true(asked.http2)
    assert_true(asked.server_config(AppConfig()).http2)
    for on in [String("1"), String("true")]:
        _ = setenv("M0_HTTP2", on, True)
        assert_true(ServeOptions.from_env().http2, on)
    _ = setenv("M0_HTTP2", "0", True)
    assert_false(ServeOptions.from_env().http2)
    _ = setenv("M0_HTTP2", "yes", True)
    var junk = ServeOptions.from_env()
    assert_false(junk.http2)
    assert_equal(len(junk.env_ignored), 1)
    assert_true("M0_HTTP2" in junk.env_ignored[0], junk.env_ignored[0])
    _clear_env()


def test_ws_origins_come_from_the_flag_over_the_environment() raises:
    """`--ws-origin` is repeatable and replaces `M0_WS_ORIGIN`'s list
    rather than adding to it; each is normalised as the check compares it,
    a value that is not an origin is a usage error, and junk in the
    environment is said once and leaves same-origin alone (SPEC I48)."""
    _clear_env()
    assert_equal(len(ServeOptions.from_env().ws_origins), 0)
    var flagged = _parse(
        [
            String("m.wsgi"), String("--ws-origin"), String("HTTPS://App.example.com/"),
            String("--ws-origin"), String("*"),
        ]
    )
    assert_equal(len(flagged.ws_origins), 2)
    assert_equal(flagged.ws_origins[0], "https://app.example.com")
    assert_equal(flagged.ws_origins[1], "*")
    assert_true(_fails([String("m.wsgi"), String("--ws-origin"), String("app.example.com")]))
    _ = setenv("M0_WS_ORIGIN", "https://a.example, http://localhost:5173", True)
    var env = ServeOptions.from_env()
    assert_equal(len(env.ws_origins), 2)
    assert_equal(env.ws_origins[1], "http://localhost:5173")
    var over = parse_args(
        [String("m.wsgi"), String("--ws-origin"), String("https://b.example")], env
    )
    assert_equal(len(over.ws_origins), 1)
    assert_equal(over.ws_origins[0], "https://b.example")
    _ = setenv("M0_WS_ORIGIN", "https://a.example,a.example", True)
    var junk = ServeOptions.from_env()
    assert_equal(len(junk.ws_origins), 0)
    assert_equal(len(junk.env_ignored), 1)
    assert_true("M0_WS_ORIGIN" in junk.env_ignored[0], junk.env_ignored[0])
    _clear_env()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
