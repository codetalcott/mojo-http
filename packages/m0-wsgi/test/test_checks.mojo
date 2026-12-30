"""Tests for `m0serve`'s check list: the one description of every refusal.

`main` stops at the list's first failure and `--doctor` renders all of it,
so what these pin -- which rules a configuration trips, in what order, with
what code and what line -- is what both of them do. Same charter as
`test_cli`: no interpreter, no libpq, no MAX. Every fact the list needs
arrives as a value (`CheckFacts`, the interpreter's report, the import's
outcome), which is what lets each be supplied by hand; `smoke-doctor` holds
the built binary to the same answers from the outside.

The order tests are the point. A configuration that trips two rules exits
with the FIRST one's code, and the two lists this replaced had drifted on
exactly that: the server raised on the 127th mount after the bind (exit 1)
while the doctor said 0.
"""

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from m0_server.c.process import DESCRIPTOR_MARGIN
from src.checks import (
    ServeCheck,
    CheckFacts,
    flag_checks,
    startup_descriptors,
    startup_descriptors_bound,
    interpreter_checks,
    app_checks,
    first_refusal,
    pg_listen_needs_libpq,
    realtime_without_wsgi,
    HOLD_MOUNT_NEEDS_KEY,
    HOLD_MOUNT_NEEDS_REALTIME,
    MOUNTS_WITHOUT_PYTHON,
    COMPILED_MOUNT_UNDER_THREADS,
    PARALLEL_RUNTIME_FORKED,
    PG_LISTEN_NEEDS_REALTIME,
    PG_LISTEN_FORKED_ON_MACOS,
    REALTIME_ASGI_CONFLICT,
)
from src.cli import (
    ServeOptions,
    parse_args,
    EXIT_CONFIG,
    EXIT_STARTUP,
    EXIT_USAGE,
    MAX_AUTO_BLOCKING_THREADS,
    MAX_MOUNTS,
)
from src.threaded import (
    FreeThreadingReport,
    refusal_message,
    EXIT_NOT_FREE_THREADED,
)


comptime MISSING = "/no/such/m0serve/dir"


def _opts(args: List[String]) raises -> ServeOptions:
    """A parsed command line over the hard defaults: the environment is
    never consulted, and `--app-dir` defaults to `.`, which exists."""
    return parse_args(args, ServeOptions())


def _facts(
    macos: Bool = False, parallel_runtime: Bool = False, grant_key: Bool = True
) -> CheckFacts:
    """Facts by hand. The libpq probe, when a test wants one, is recorded on
    top (`CheckFacts.libpq`), as `m0serve`'s `_check_facts` records it."""
    return CheckFacts(macos, parallel_runtime, grant_key)


def _names(checks: List[ServeCheck]) -> String:
    var out = String("")
    for i in range(len(checks)):
        if i > 0:
            out += ","
        out += checks[i].name
    return out^


def _failed(checks: List[ServeCheck]) -> String:
    var out = String("")
    for i in range(len(checks)):
        if not checks[i].ok:
            if out.byte_length() > 0:
                out += ","
            out += checks[i].name
    return out^


def _first(checks: List[ServeCheck]) raises -> ServeCheck:
    var refused = first_refusal(checks)
    assert_true(Bool(refused), "expected a refusal in " + _names(checks))
    return refused.value().copy()


def _mounts(n: Int) raises -> ServeOptions:
    """`n` WSGI mounts, as `--mount /aN=app.wsgi` would give them."""
    var args = List[String]()
    for i in range(n):
        args.append(String("--mount"))
        args.append("/a" + String(i) + "=app.wsgi")
    return _opts(args)


def _report(free_threaded_build: Bool, gil_enabled: Bool) -> FreeThreadingReport:
    return FreeThreadingReport(String("3.14.7"), free_threaded_build, gil_enabled)


# --- the flags: before the bind ---------------------------------------------


def test_a_plain_configuration_passes_every_rule_it_meets() raises:
    """The positional spec with nothing else: the three rules that always
    apply, all passing, and nothing for the server to refuse."""
    var checks = flag_checks(_opts([String("app.wsgi")]), _facts())
    assert_equal(_names(checks), "port,address,app-dir,threads-vs-workers,max-connections,replay-frames,workers-vs-parallel-runtime")
    assert_false(Bool(first_refusal(checks)))
    for i in range(len(checks)):
        assert_true(checks[i].ok)
        assert_equal(checks[i].code, 0)
        assert_equal(checks[i].fix, "")


def test_the_flag_rules_are_in_the_order_the_server_applies_them() raises:
    """Every rule the flags can meet, at once, in `main`'s order. A rule
    moved in the list moves for the server and the doctor together, so this
    is the gate that sees a reorder: the first failure decides the code."""
    var opts = _opts([
        String("--mount"), String("/=app.wsgi"),
        String("--mount"), String("/n=mojo"),
        String("--mount"), String("/h=hold"),
        String("--realtime"),
        String("--pg-listen"), String("postgres://db/x"),
        String("--static"), String("/s=."),
        String("--reload-dir"), String("."),
    ])
    var facts = _facts()
    facts.libpq(String(""), String("libpq 16.4 at /usr/lib/libpq.so"))
    var checks = flag_checks(opts, facts)
    assert_equal(
        _names(checks),
        "port,address,app-dir,static-dir,reload-dir,threads-vs-workers,protocol-vs-realtime,"
        + "pg-listen,mounts-without-python,hold-mount-vs-realtime,hold-mount-key,"
        + "compiled-mount-vs-threads,compiled-mount-threads,mount-lanes,"
        + "max-connections,replay-frames,workers-vs-parallel-runtime",
    )
    assert_false(Bool(first_refusal(checks)), _failed(checks))
    assert_equal(checks[7].detail, "libpq 16.4 at /usr/lib/libpq.so")
    # The journal's cap (78) follows the usage rules: a configuration that
    # trips both is refused as one that cannot be read (2), as it was before
    # the cap existed.
    var c = _first(flag_checks(
        _opts([
            String("app.wsgi"), String("--replay-frames"), String("5000"),
            String("--pg-listen"), String("postgres://db/x"),
        ]),
        _facts(),
    ))
    assert_equal(c.name, "pg-listen-vs-realtime")
    assert_equal(c.code, EXIT_USAGE)


def test_a_journal_deeper_than_the_cap_is_refused_with_78() raises:
    """`--replay-frames` (and `M0_REPLAY_FRAMES`, which resolves into the same
    option) above 4096 is refused through the list, with or without
    `--realtime`; 0 and the cap itself pass. Under `--realtime` each loop
    keeps that many frames of up to 64 KB, and a full journal shifts its
    entries per publish; without it no loop keeps one, and the doctor's
    detail says so beside the configured depth.

    covers: I43
    """
    var c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--replay-frames"), String("4097")]),
        _facts(),
    ))
    assert_equal(c.name, "replay-frames")
    assert_equal(c.code, 78)
    assert_true("4097" in c.detail, c.detail)
    assert_true("4096" in c.detail, c.detail)
    assert_true("with or without --realtime" in c.detail, c.detail)
    var plain = flag_checks(_opts([String("app.wsgi")]), _facts())
    var quiet = plain[len(plain) - 2].copy()
    assert_equal(quiet.name, "replay-frames")
    assert_equal(
        quiet.detail,
        "configured journal depth 64, unused: a journal is kept only under --realtime",
    )
    var live = flag_checks(_opts([String("app.wsgi"), String("--realtime")]), _facts())
    var kept = live[len(live) - 2].copy()
    assert_equal(kept.name, "replay-frames")
    assert_equal(kept.detail, "configured journal depth 64, kept by each loop")
    c = _first(flag_checks(
        _opts([
            String("app.wsgi"), String("--realtime"),
            String("--replay-frames"), String("100000"),
        ]),
        _facts(),
    ))
    assert_equal(c.name, "replay-frames")
    assert_equal(c.code, 78)
    for ok in [String("0"), String("64"), String("4096")]:
        var checks = flag_checks(
            _opts([String("app.wsgi"), String("--replay-frames"), ok]),
            _facts(),
        )
        assert_false(Bool(first_refusal(checks)), ok + ": " + _failed(checks))


def test_more_connections_than_a_loop_holds_are_refused_with_78() raises:
    """`--max-connections` (and `M0_MAX_CONNECTIONS`, which resolves into
    the same option) above 65536 is refused through the list; 1 and the cap
    itself pass, and the doctor's detail names the configured count and the
    streams it leaves room for (SPEC C20). The default is 1024, 1008 of them
    streams.

    covers: C20
    """
    var c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--max-connections"), String("65537")]),
        _facts(),
    ))
    assert_equal(c.name, "max-connections")
    assert_equal(c.code, 78)
    assert_true("65537" in c.detail, c.detail)
    assert_true("--workers or --threads" in c.fix, c.fix)
    var plain = flag_checks(_opts([String("app.wsgi")]), _facts())
    var rule = plain[len(plain) - 3].copy()
    assert_equal(rule.name, "max-connections")
    assert_equal(
        rule.detail, "1024 connections per loop, streams taking up to 1008"
    )
    for ok in [String("1"), String("64"), String("65536")]:
        var checks = flag_checks(
            _opts([String("app.wsgi"), String("--max-connections"), ok]),
            _facts(),
        )
        assert_false(Bool(first_refusal(checks)), ok + ": " + _failed(checks))


def test_the_directories_refuse_with_1_and_name_what_is_missing() raises:
    var checks = flag_checks(
        _opts([String("app.wsgi"), String("--app-dir"), String(MISSING)]), _facts()
    )
    var c = _first(checks)
    assert_equal(c.name, "app-dir")
    assert_equal(c.code, EXIT_STARTUP)
    assert_equal(c.detail, "app dir does not exist: " + String(MISSING))
    assert_true("app.wsgi" in c.fix, c.fix)
    assert_false(c.usage)
    assert_true(c.prefixed)

    c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--static"), "/s=" + String(MISSING)]), _facts()
    ))
    assert_equal(c.name, "static-dir")
    assert_equal(c.code, EXIT_STARTUP)
    assert_equal(c.detail, "static dir does not exist: " + String(MISSING))

    c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--reload"), String("--reload-dir"), String(MISSING)]),
        _facts(),
    ))
    assert_equal(c.name, "reload-dir")
    assert_equal(c.code, EXIT_STARTUP)
    assert_equal(c.detail, "reload dir does not exist: " + String(MISSING))


def test_two_missing_static_dirs_are_two_entries_and_the_first_is_refused() raises:
    """The server names the first; the doctor lists both."""
    var checks = flag_checks(
        _opts([
            String("app.wsgi"),
            String("--static"), String("/s=/no/such/one"),
            String("--static"), String("/t=/no/such/two"),
        ]),
        _facts(),
    )
    assert_equal(_failed(checks), "static-dir,static-dir")
    assert_equal(_first(checks).detail, "static dir does not exist: /no/such/one")


def test_the_usage_conflicts_refuse_with_2_after_printing_the_usage() raises:
    var c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--workers"), String("2"), String("--threads"), String("2")]),
        _facts(),
    ))
    assert_equal(c.name, "threads-vs-workers")
    assert_equal(c.code, EXIT_USAGE)
    assert_true(c.usage)
    assert_true("mutually exclusive" in c.detail, c.detail)

    c = _first(flag_checks(
        _opts([String("app.wsgi"), String("--protocol"), String("asgi"), String("--realtime")]),
        _facts(),
    ))
    assert_equal(c.name, "protocol-vs-realtime")
    assert_equal(c.code, EXIT_USAGE)
    assert_true(c.usage)
    assert_equal(c.detail, String(REALTIME_ASGI_CONFLICT))


def test_pg_listen_is_one_rule_named_by_what_stops_it() raises:
    var base: List[String] = [String("app.wsgi"), String("--pg-listen"), String("postgres://db/x")]
    # Without --realtime, whatever else.
    var c = _first(flag_checks(_opts(base.copy()), _facts()))
    assert_equal(c.name, "pg-listen-vs-realtime")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(PG_LISTEN_NEEDS_REALTIME))

    # A forked worker on macOS, by --workers or by --reload; not on Linux,
    # and not with --spawn-workers.
    var forked = base.copy()
    forked.append(String("--realtime"))
    forked.append(String("--workers"))
    forked.append(String("2"))
    c = _first(flag_checks(_opts(forked.copy()), _facts(macos=True)))
    assert_equal(c.name, "pg-listen-vs-fork")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(PG_LISTEN_FORKED_ON_MACOS))
    var reload = base.copy()
    reload.append(String("--realtime"))
    reload.append(String("--reload"))
    assert_equal(_first(flag_checks(_opts(reload.copy()), _facts(macos=True))).name, "pg-listen-vs-fork")
    var spawned = forked.copy()
    spawned.append(String("--spawn-workers"))
    var facts = _facts(macos=True)
    assert_true(pg_listen_needs_libpq(_opts(spawned.copy()), facts))
    facts.libpq(String(""), String("libpq 16.4 at /x"))
    assert_false(Bool(first_refusal(flag_checks(_opts(spawned.copy()), facts))))
    var linux = _facts(macos=False)
    assert_true(pg_listen_needs_libpq(_opts(forked.copy()), linux))

    # The library, which the caller probes where the list reaches it.
    var fine = base.copy()
    fine.append(String("--realtime"))
    var missing = _facts()
    missing.libpq(String("libpq not found (tried /a, /b)"), String(""))
    c = _first(flag_checks(_opts(fine.copy()), missing))
    assert_equal(c.name, "pg-listen-libpq")
    assert_equal(c.code, EXIT_CONFIG)
    assert_equal(c.detail, "libpq not found (tried /a, /b)")
    # A caller that skipped the probe is refused, never passed: a listener
    # whose library was never looked for is the silent listener this is for.
    c = _first(flag_checks(_opts(fine.copy()), _facts()))
    assert_equal(c.name, "pg-listen-libpq")
    assert_equal(c.code, EXIT_CONFIG)


def test_pg_listen_needs_libpq_only_where_the_list_reaches_it() raises:
    """The server opened the library only after the two usage refusals
    passed; the caller asks this and nothing else."""
    assert_false(pg_listen_needs_libpq(_opts([String("app.wsgi")]), _facts()))
    assert_false(pg_listen_needs_libpq(
        _opts([String("app.wsgi"), String("--pg-listen"), String("x")]), _facts()
    ))
    assert_false(pg_listen_needs_libpq(
        _opts([String("app.wsgi"), String("--pg-listen"), String("x"), String("--realtime"), String("--reload")]),
        _facts(macos=True),
    ))
    assert_true(pg_listen_needs_libpq(
        _opts([String("app.wsgi"), String("--pg-listen"), String("x"), String("--realtime")]),
        _facts(macos=True),
    ))


def test_the_mount_rules_refuse_with_2() raises:
    var c = _first(flag_checks(_opts([String("--mount"), String("/native=mojo")]), _facts()))
    assert_equal(c.name, "mounts-without-python")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(MOUNTS_WITHOUT_PYTHON))

    var hold: List[String] = [String("--mount"), String("/=app.wsgi"), String("--mount"), String("/s=hold")]
    c = _first(flag_checks(_opts(hold.copy()), _facts()))
    assert_equal(c.name, "hold-mount-vs-realtime")
    assert_equal(c.detail, String(HOLD_MOUNT_NEEDS_REALTIME))
    var hold_rt = hold.copy()
    hold_rt.append(String("--realtime"))
    c = _first(flag_checks(_opts(hold_rt.copy()), _facts(grant_key=False)))
    assert_equal(c.name, "hold-mount-key")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(HOLD_MOUNT_NEEDS_KEY))
    assert_false(Bool(first_refusal(flag_checks(_opts(hold_rt.copy()), _facts(grant_key=True)))))

    var mojo: List[String] = [String("--mount"), String("/=app.wsgi"), String("--mount"), String("/n=mojo")]
    var threads = mojo.copy()
    threads.append(String("--threads"))
    threads.append(String("2"))
    c = _first(flag_checks(_opts(threads.copy()), _facts()))
    assert_equal(c.name, "compiled-mount-vs-threads")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(COMPILED_MOUNT_UNDER_THREADS))

    var two = mojo.copy()
    two.append(String("--mount"))
    two.append(String("/m=mojo"))
    two.append(String("--blocking-threads"))
    two.append(String("1"))
    c = _first(flag_checks(_opts(two.copy()), _facts()))
    assert_equal(c.name, "compiled-mount-threads")
    assert_equal(c.code, EXIT_USAGE)
    assert_true("need 2" in c.detail, c.detail)
    assert_equal(c.fix, "add --blocking-threads 2 or more")
    # `--workers N` alone is not refused: the pool is the server's to size.
    var prefork = mojo.copy()
    prefork.append(String("--workers"))
    prefork.append(String("2"))
    assert_false(Bool(first_refusal(flag_checks(_opts(prefork.copy()), _facts()))))


def test_more_mounts_than_a_pool_has_lanes_are_refused_with_78() raises:
    """The follow-up to B14: `add_lane` raises past the wake block, which
    under the zero-config pool happened inside the worker AFTER the bind
    while the doctor said 0. The cap is the pool's own constant.

    covers: M28
    """
    assert_equal(MAX_MOUNTS, 126)
    var at_cap = flag_checks(_mounts(MAX_MOUNTS), _facts())
    assert_false(Bool(first_refusal(at_cap)), _failed(at_cap))
    var over = flag_checks(_mounts(MAX_MOUNTS + 1), _facts())
    var c = _first(over)
    assert_equal(c.name, "mount-lanes")
    assert_equal(c.code, EXIT_CONFIG)
    assert_true("127 applications are mounted" in c.detail, c.detail)
    assert_true("at most 126" in c.detail, c.detail)
    assert_true("at most 126" in c.fix, c.fix)
    # Whatever the pool: an explicit --blocking-threads 0 is refused too,
    # because one ASGI mount among them puts the set on the pool, and which
    # are ASGI is known only after the import.
    var none = _mounts(MAX_MOUNTS + 1)
    none.blocking_threads = 0
    none.blocking_threads_set = True
    assert_equal(_first(flag_checks(none, _facts())).name, "mount-lanes")


def test_a_forked_worker_beside_the_parallel_runtime_is_refused_with_2() raises:
    var opts = _opts([String("app.wsgi"), String("--workers"), String("2")])
    var c = _first(flag_checks(opts, _facts(parallel_runtime=True)))
    assert_equal(c.name, "workers-vs-parallel-runtime")
    assert_equal(c.code, EXIT_USAGE)
    assert_equal(c.detail, String(PARALLEL_RUNTIME_FORKED))
    assert_false(Bool(first_refusal(flag_checks(opts, _facts(parallel_runtime=False)))))
    # The passing detail says why it passes: smoke-serve-parallel-runtime
    # reads "exec" out of it under --spawn-workers.
    var spawned = _opts([
        String("app.wsgi"), String("--workers"), String("2"), String("--spawn-workers"),
    ])
    var checks = flag_checks(spawned, _facts(parallel_runtime=True))
    assert_false(Bool(first_refusal(checks)))
    assert_true("exec" in checks[len(checks) - 1].detail, checks[len(checks) - 1].detail)


def test_a_port_out_of_range_is_one_failure_not_two() raises:
    """A port past 65535 fails the `port` rule alone: `address` parses the
    host with a placeholder port, so it fails only on the host's own cause.
    A bad port with a good host is one failure; a bad port with a bad host
    is two, each named, so the doctor reports every problem at once."""
    var high = _opts([String("app.wsgi")])
    high.port = 70000
    assert_equal(_failed(flag_checks(high, _facts())), "port")
    var both = _opts([String("app.wsgi"), String("--host"), String("fe80::1%en0")])
    both.port = 0
    assert_equal(_failed(flag_checks(both, _facts())), "port,address")
    var host_only = _opts([String("app.wsgi"), String("--host"), String("fe80::1%en0")])
    assert_equal(_failed(flag_checks(host_only, _facts())), "address")


def test_the_first_failure_is_the_earliest_rule_not_the_largest_code() raises:
    """Four pairs where the codes differ, so a reorder changes the exit."""
    # A port the environment set to 0 (78) before a missing directory (1).
    var zero = _opts([String("app.wsgi"), String("--app-dir"), String(MISSING)])
    zero.port = 0
    var first = _first(flag_checks(zero, _facts()))
    assert_equal(first.name, "port")
    assert_equal(first.code, EXIT_CONFIG)
    # A missing directory (1) before a usage conflict (2).
    var c = _first(flag_checks(
        _opts([
            String("app.wsgi"), String("--app-dir"), String(MISSING),
            String("--workers"), String("2"), String("--threads"), String("2"),
        ]),
        _facts(),
    ))
    assert_equal(c.name, "app-dir")
    assert_equal(c.code, EXIT_STARTUP)
    # A compiled mount with no thread (2) before the lane cap (78).
    var over = _mounts(MAX_MOUNTS + 1)
    over.mount_prefixes.append(String("/native"))
    over.mount_modules.append(String("mojo"))
    over.mount_attributes.append(String("application"))
    over.mount_explicit.append(True)
    over.mojo_mounts.append(len(over.mount_prefixes) - 1)
    over.blocking_threads = 0
    over.blocking_threads_set = True
    var checks = flag_checks(over, _facts())
    assert_equal(_failed(checks), "compiled-mount-threads,mount-lanes")
    assert_equal(_first(checks).code, EXIT_USAGE)
    # An absent libpq (78) before the mount rules (2).
    var pg = _opts([
        String("--mount"), String("/native=mojo"),
        String("--realtime"), String("--pg-listen"), String("x"),
    ])
    var facts = _facts()
    facts.libpq(String("no libpq"), String(""))
    checks = flag_checks(pg, facts)
    assert_equal(_failed(checks), "pg-listen-libpq,mounts-without-python")
    assert_equal(_first(checks).code, EXIT_CONFIG)


# --- the interpreter: before the import -------------------------------------


def test_the_threaded_guard_is_the_interpreters_one_rule() raises:
    """Empty without --threads; under it, 78 on a GIL-enabled interpreter,
    printed as `require_free_threading` always printed it -- the line names
    its package, so the server does not prefix it."""
    var single = _opts([String("app.wsgi")])
    assert_equal(len(interpreter_checks(single, _report(False, True))), 0)
    var threads = _opts([String("app.wsgi"), String("--threads"), String("4")])
    var gil = _report(False, True)
    var checks = interpreter_checks(threads, gil)
    var c = _first(checks)
    assert_equal(c.name, "free-threading")
    assert_equal(c.code, EXIT_NOT_FREE_THREADED)
    assert_equal(c.detail, refusal_message(4, gil))
    assert_false(c.prefixed)
    assert_true("--workers" in c.fix, c.fix)
    var ft = interpreter_checks(threads, _report(True, False))
    assert_equal(_names(ft), "free-threading")
    assert_false(Bool(first_refusal(ft)))


# --- the application: after the import --------------------------------------


def test_an_import_that_failed_is_the_whole_list() raises:
    """Every later rule would be judged against an application that is not
    there, so the doctor stops where the server does."""
    var opts = _opts([String("nosuch.wsgi"), String("--realtime")])
    var checks = app_checks(opts, String("No module named 'nosuch'"), False, None)
    assert_equal(_names(checks), "application")
    var c = _first(checks)
    assert_equal(c.code, EXIT_STARTUP)
    assert_equal(
        c.detail,
        "could not load nosuch.wsgi:application from .: No module named 'nosuch'",
    )


def test_a_descriptor_limit_below_the_startup_is_refused_before_anything_starts() raises:
    """A hard limit that cannot hold what the configuration opens before its
    first connection, and a stream reserve's worth beside it, is refused
    with 78 naming the limit, the count and the fix, rather than started to
    run out; unknown (-1), the rule is not evaluated.

    covers: C22
    """
    var pooled = _opts([String("app.wsgi"), String("--blocking-threads"), String("16")])
    assert_equal(startup_descriptors(pooled, False), 80)
    var low = app_checks(pooled, None, False, None, descriptor_limit=40)
    assert_equal(_failed(low), "descriptor-floor")
    var c = _first(low)
    assert_equal(c.code, EXIT_CONFIG)
    assert_true("the open-file limit is 40" in c.detail, c.detail)
    assert_true("about 80 descriptors" in c.detail, c.detail)
    assert_true("16 handler thread(s)" in c.detail, c.detail)
    assert_true("lower --blocking-threads" in c.fix, c.fix)
    var enough = app_checks(pooled, None, False, None, descriptor_limit=80 + DESCRIPTOR_MARGIN)
    assert_equal(_failed(enough), "")
    assert_equal(_names(enough), "application,descriptor-floor")
    assert_equal(_names(app_checks(pooled, None, False, None)), "application")
    # An ASGI application's executor takes the lane and the pool is off.
    assert_equal(startup_descriptors(pooled, True), 24)
    var inline = _opts([String("app.wsgi"), String("--blocking-threads"), String("0")])
    assert_equal(startup_descriptors(inline, False), 8)
    var three = _opts([String("app.wsgi"), String("--blocking-threads"), String("2"), String("--threads"), String("3")])
    assert_equal(startup_descriptors(three, False), 8 + 3 * 16)


def test_a_queue_timeout_with_nothing_to_time_is_refused_with_78() raises:
    """`--queue-timeout` times the wait for a handler thread, so a server
    with none is refused, naming the fix: `--workers N` alone, whose
    application runs on the loop, and an ASGI application, which queues
    inside its own. A WSGI pool passes, a compiled mount's pool passes, and
    without the flag the rule is not there. With the pool's rings off
    (`M0_POOL_RING=0`) the loop cannot see the queue, and that is refused
    before the application is imported.

    covers: E49
    """
    var on_loop = _opts([
        String("app.wsgi"), String("--workers"), String("4"),
        String("--queue-timeout"), String("1000"),
    ])
    var c = _first(app_checks(on_loop, None, False, None))
    assert_equal(c.name, "queue-timeout-threads")
    assert_equal(c.code, EXIT_CONFIG)
    assert_true("runs on the event loop" in c.detail, c.detail)
    assert_true("add --blocking-threads 1" in c.fix, c.fix)
    c = _first(app_checks(on_loop, None, True, None))
    assert_equal(c.name, "queue-timeout-threads")
    assert_equal(c.code, EXIT_CONFIG)
    assert_true("an ASGI application has none" in c.detail, c.detail)

    var pooled = _opts([
        String("app.wsgi"), String("--blocking-threads"), String("2"),
        String("--queue-timeout"), String("1000"),
    ])
    var checks = app_checks(pooled, None, False, None)
    assert_equal(_names(checks), "application,queue-timeout-threads")
    assert_equal(_failed(checks), "")
    assert_true("1000 ms at most for one of 2 handler thread(s)" in checks[1].detail, checks[1].detail)
    var compiled = _opts([
        String("--mount"), String("/=app.asgi"), String("--mount"), String("/n=mojo"),
        String("--blocking-threads"), String("2"), String("--queue-timeout"), String("1000"),
    ])
    compiled.asgi_mounts.append(0)
    assert_equal(_failed(app_checks(compiled, None, True, None)), "")
    var untimed = _opts([String("app.wsgi"), String("--workers"), String("4")])
    assert_equal(_names(app_checks(untimed, None, False, None)), "application")

    var blind = _facts()
    blind.pool_rings = False
    c = _first(flag_checks(pooled, blind))
    assert_equal(c.name, "queue-timeout-vs-rings")
    assert_equal(c.code, EXIT_CONFIG)
    assert_equal(c.fix, "unset M0_POOL_RING")
    assert_equal(_failed(flag_checks(pooled, _facts())), "")
    assert_equal(_failed(flag_checks(untimed, blind)), "")


def test_the_application_rules_are_in_the_order_the_server_applies_them() raises:
    """All four at once: a mounted server with realtime, an ASGI mount (so
    the executor runs) and a WSGI mount the explicit pool leaves unserved,
    on a free-threaded build."""
    var opts = _opts([
        String("--mount"), String("/=app.wsgi"),
        String("--mount"), String("/b=b.wsgi"),
        String("--mount"), String("/feed=feed.asgi"),
        String("--realtime"), String("--blocking-threads"), String("1"),
    ])
    opts.asgi_mounts.append(2)
    var checks = app_checks(opts, None, True, _report(True, False))
    assert_equal(
        _names(checks),
        "application,realtime-vs-asgi,asgi-vs-free-threading,wsgi-mount-threads",
    )
    assert_equal(_failed(checks), "asgi-vs-free-threading,wsgi-mount-threads")
    var c = _first(checks)
    assert_equal(c.code, EXIT_NOT_FREE_THREADED)
    assert_true("modular/modular#5726" in c.detail, c.detail)
    var last = checks[len(checks) - 1].copy()
    assert_equal(last.code, EXIT_CONFIG)
    assert_true("1 WSGI mount(s) would have no handler thread" in last.detail, last.detail)
    assert_equal(last.fix, "add --blocking-threads 2 or more")
    # No report, no executor rule: a doctor whose probe failed invents none.
    assert_equal(
        _names(app_checks(opts, None, True, None)),
        "application,realtime-vs-asgi,wsgi-mount-threads",
    )


def test_realtime_over_an_asgi_application_is_refused_with_1() raises:
    """The detected half of `protocol-vs-realtime`, with its line, and a
    different code: the import has already run."""
    var opts = _opts([String("app.asgi"), String("--realtime")])
    var c = _first(app_checks(opts, None, True, _report(False, True)))
    assert_equal(c.name, "realtime-vs-asgi")
    assert_equal(c.code, EXIT_STARTUP)
    assert_equal(c.detail, String(REALTIME_ASGI_CONFLICT))
    assert_false(Bool(first_refusal(app_checks(opts, None, False, _report(False, True)))))


def test_realtime_without_wsgi_asks_what_a_mount_is() raises:
    assert_true(realtime_without_wsgi(_opts([String("app.asgi")]), True))
    assert_false(realtime_without_wsgi(_opts([String("app.wsgi")]), False))
    var mixed = _opts([
        String("--mount"), String("/=app.wsgi"), String("--mount"), String("/feed=feed.asgi"),
    ])
    mixed.asgi_mounts.append(1)
    assert_false(realtime_without_wsgi(mixed, True))
    # One Mojo mount and one ASGI mount: nothing could ever take a hold.
    var none = _opts([
        String("--mount"), String("/n=mojo"), String("--mount"), String("/feed=feed.asgi"),
    ])
    none.asgi_mounts.append(1)
    assert_true(realtime_without_wsgi(none, True))


def test_the_startup_bound_is_the_most_the_import_can_make_it() raises:
    """`startup_descriptors_bound` (SPEC C21, C25), what the raise asks for
    beside the connections and what they are fitted under, before the
    import says whether there is an executor: the larger of the executor's
    estimate and the pool's, a pool the flags leave to the import counted
    at its automatic size.

    covers: C25
    """
    var unset = _opts([String("app.wsgi")])
    assert_equal(startup_descriptors_bound(unset), 8 + (8 + 4 * MAX_AUTO_BLOCKING_THREADS))
    var two = _opts([String("app.wsgi"), String("--blocking-threads"), String("2")])
    assert_equal(startup_descriptors_bound(two), 24)
    var none = _opts([String("app.wsgi"), String("--blocking-threads"), String("0")])
    assert_equal(startup_descriptors_bound(none), 8 + 16, "an executor's channels were not counted")
    var loops = _opts([String("app.wsgi"), String("--blocking-threads"), String("16"), String("--threads"), String("2")])
    assert_equal(startup_descriptors_bound(loops), 8 + 2 * (8 + 4 * 16))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
