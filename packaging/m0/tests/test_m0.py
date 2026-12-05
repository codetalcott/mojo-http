"""The verdicts no CI leg can reach by running on the machine they refuse.

`smoke-m0-wheel` runs this with the INSTALLED wheel's interpreter, so what
is imported is the wheel, not the tree. The refusals a machine CAN be put
into -- the wrong mojo, no cc, a foreign prefix -- are the smoke's own arms;
these are the rest: a platform nothing here runs on, a cc that cannot link,
gcc without the name cc, a doctor format from another m0, and the command
line's exit 2.
"""

import contextlib
import io
import json
import unittest

import os
import tempfile
from pathlib import Path

import signal
import subprocess
import sys
import threading
import time

import m0
from m0 import build, checks, cli, dev, doctor, image, new, paths


class Platform(unittest.TestCase):
    def test_the_three_supported(self):
        for system, machine, libc in (
            ("darwin", "arm64", ""),
            ("linux", "x86_64", "glibc"),
            ("linux", "aarch64", "glibc"),
        ):
            self.assertTrue(checks.platform_verdict(system, machine, libc).ok)

    def test_refused_with_78_and_no_fix_offered(self):
        for system, machine, libc in (
            ("linux", "x86_64", "not-glibc"),
            ("darwin", "x86_64", ""),
            ("win32", "AMD64", ""),
            ("linux", "riscv64", "glibc"),
        ):
            got = checks.platform_verdict(system, machine, libc)
            self.assertFalse(got.ok)
            self.assertEqual(got.exit, 78)
            self.assertIn("no fix", got.fix)
            self.assertTrue(got.sentence().startswith("m0: Mojo has no toolchain for "))


class Compiler(unittest.TestCase):
    def test_gcc_without_the_name_cc_is_refused_and_says_so(self):
        got = checks.compiler_verdict("linux", True, None, "gcc", None, "FIX")
        self.assertFalse(got.ok)
        self.assertIn("named cc", got.detail)
        self.assertIn("gcc", got.fix)

    def test_a_cc_that_cannot_link_is_refused_with_its_own_words(self):
        got = checks.compiler_verdict(
            "linux", True, "/usr/bin/cc", None, "ld: cannot find crti.o", "FIX"
        )
        self.assertFalse(got.ok)
        self.assertIn("crti.o", got.detail)
        self.assertEqual(got.fix, "FIX")

    def test_macos_without_the_tools_never_reaches_cc(self):
        got = checks.compiler_verdict("darwin", False, "/usr/bin/cc", None, None, "")
        self.assertFalse(got.ok)
        self.assertEqual(got.fix, "xcode-select --install")

    def test_a_cc_that_links_passes(self):
        self.assertTrue(
            checks.compiler_verdict("linux", True, "/usr/bin/cc", None, None, "").ok
        )


class Pair(unittest.TestCase):
    def test_the_sentence(self):
        got = checks.gated_verdict("0.1.0", "1.2.0", ["1.1.0"])
        self.assertEqual(
            got.sentence(),
            "m0: m0 0.1.0 is gated on mojo 1.1.0 and this environment has "
            "mojo 1.2.0 (uv add --dev 'mojo==1.1.0')",
        )

    def test_equality_is_string_equality(self):
        self.assertFalse(checks.gated_verdict("0.1.0", "1.1.0.post1", ["1.1.0"]).ok)
        self.assertTrue(checks.gated_verdict("0.1.0", "1.1.0", ["1.1.0"]).ok)

    def test_beside_max_the_fix_moves_both_pins(self):
        """`max-core` pins its `mojo-compiler` exactly, as `mojo` does
        (max-core 26.6.0 and mojo 1.1.0 both require mojo-compiler==1.1.0),
        so with one installed, `uv add` of the new `mojo` alone cannot
        resolve: the one command that upgrades names both."""
        got = checks.gated_verdict("0.4.0", "1.1.0", ["1.2.0"], "26.6.0", ["26.7.0"])
        self.assertEqual(
            got.sentence(),
            "m0: m0 0.4.0 is gated on mojo 1.2.0 and this environment has "
            "mojo 1.1.0 (uv add --dev 'mojo==1.2.0' 'max-core==26.7.0')",
        )
        got = checks.gated_verdict("0.4.0", "1.1.0", ["1.2.0"], None, ["26.7.0"])
        self.assertEqual(got.fix, "uv add --dev 'mojo==1.2.0'")

    def test_a_foreign_prefix_is_asked_before_anything_else(self):
        got = checks.installed_verdict("/x", True, False, "1.1.0", True, ["1.1.0"])
        self.assertEqual(
            got.sentence(),
            "m0: this m0 runs from /x, not this project's .venv (uv run m0 <command>)",
        )


class TheList(unittest.TestCase):
    def test_order(self):
        self.assertEqual(
            [name for name, _ in checks.CHECKS],
            ["platform", "mojo-installed", "mojo-gated", "max-gated", "c-compiler",
             "patchelf", "project"],
        )

    def test_patchelf_is_asked_by_a_release_build_alone(self):
        """A development build relocates nothing, so a missing patchelf must
        not refuse it, and neither does the doctor; only `build --release`
        asks."""
        listed = list(checks.CHECKS)
        none = checks.Result("patchelf", False, "no patchelf", "install it")
        checks.CHECKS[:] = [
            (n, (lambda project, r=none: r) if n == "patchelf"
             else (lambda project: checks.Result(n, True, "")))
            for n, _ in listed
        ]
        try:
            self.assertIsNone(checks.preflight(Path(".")))
            self.assertIs(checks.preflight(Path("."), release=True), none)
            self.assertNotIn(none, checks.run_all(Path(".")))
        finally:
            checks.CHECKS[:] = listed


class Patchelf(unittest.TestCase):
    def test_linux_without_it_is_refused_with_the_fix_and_78(self):
        got = checks.patchelf_verdict("linux", None, "apt-get install patchelf")
        self.assertFalse(got.ok)
        self.assertEqual(got.exit, 78)
        self.assertEqual(
            got.sentence(),
            "m0: m0 build --release rewrites the binary's library search path "
            "with patchelf and there is none on PATH (apt-get install patchelf)",
        )

    def test_linux_with_it_and_macos_pass(self):
        self.assertTrue(checks.patchelf_verdict("linux", "/usr/bin/patchelf", "x").ok)
        self.assertTrue(checks.patchelf_verdict("darwin", None, "x").ok)

    def test_a_release_build_refuses_before_compiling(self):
        listed = list(checks.CHECKS)
        none = checks.Result("patchelf", False, "no patchelf", "install it")
        checks.CHECKS[:] = [
            (n, (lambda project, r=none: r) if n == "patchelf"
             else (lambda project: checks.Result(n, True, "")))
            for n, _ in listed
        ]
        saved = build._mojo_build
        build._mojo_build = lambda *a, **k: self.fail("compiled past a refusal")
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                code = cli.main(["build", "--release"])
        finally:
            build._mojo_build = saved
            checks.CHECKS[:] = listed
        self.assertEqual(code, 78)
        self.assertEqual(err.getvalue(), "m0: no patchelf (install it)\n")

    def test_the_doctor_is_not_failed_by_a_missing_patchelf_on_linux(self):
        """A Linux machine that only runs `m0 build` needs no patchelf: the
        doctor's exit ignores the arm while `build --release` refuses 78."""
        listed = list(checks.CHECKS)
        gone = checks.patchelf_verdict("linux", None, "apt-get install patchelf")
        self.assertFalse(gone.ok)
        checks.CHECKS[:] = [
            (n, (lambda project, r=gone: r) if n == "patchelf"
             else (lambda project, n=n: checks.Result(n, True, "")))
            for n, _ in listed
        ]
        saved = build._mojo_build
        build._mojo_build = lambda *a, **k: self.fail("compiled past a refusal")
        try:
            results = checks.run_all(Path("."))
            self.assertTrue(all(r.ok for r in results))
            self.assertNotIn("patchelf", [r.name for r in results])
            self.assertEqual(doctor.exit_code(results, None, None), 0)
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(cli.main(["build", "--release"]), 78)
        finally:
            build._mojo_build = saved
            checks.CHECKS[:] = listed


class MaxPair(unittest.TestCase):
    def test_absent_is_optional_and_names_the_way_in(self):
        got = checks.max_verdict("0.3.0", None, ["26.6.0"])
        self.assertTrue(got.ok)
        self.assertIn("not installed", got.detail)
        self.assertIn("uv add --dev 'max-core==26.6.0'", got.detail)

    def test_another_version_is_refused_with_the_sentence(self):
        got = checks.max_verdict("0.3.0", "26.7.0", ["26.6.0"])
        self.assertEqual(
            got.sentence(),
            "m0: m0 0.3.0 is gated beside max-core 26.6.0 and this environment has "
            "max-core 26.7.0 (uv add --dev 'max-core==26.6.0')",
        )
        self.assertEqual(got.exit, 78)

    def test_the_gated_version_passes_by_string_equality(self):
        self.assertTrue(checks.max_verdict("0.3.0", "26.6.0", ["26.6.0"]).ok)
        self.assertFalse(checks.max_verdict("0.3.0", "26.6.0.post1", ["26.6.0"]).ok)


class Doctor(unittest.TestCase):
    def test_the_last_line_is_the_report(self):
        report, error = doctor.host_report('a banner\n{"m0_host":"1","ok":true}\n')
        self.assertEqual(report["ok"], True)
        self.assertIsNone(error)

    def test_another_format_is_refused_by_name(self):
        report, error = doctor.host_report('{"m0_host":"2","ok":true}\n')
        self.assertIsNone(report)
        self.assertEqual(
            error.sentence(),
            "m0: bin/server prints doctor format 2 and this m0 reads 1 (m0 build)",
        )

    def test_an_app_that_refused_before_serve_printed_no_report(self):
        self.assertEqual(doctor.host_report("app: X is not set\n"), (None, None))
        self.assertEqual(doctor.host_report('{"m0serve":"1.5.0"}\n'), (None, None))

    def test_exit_is_the_first_failed_check_then_the_app(self):
        ok = checks.Result("a", True, "")
        bad = checks.Result("b", False, "d", "f")
        self.assertEqual(doctor.exit_code([ok, bad], {"exit": 3}, None), 78)
        self.assertEqual(doctor.exit_code([ok], {"exit": 3}, None), 3)
        self.assertEqual(doctor.exit_code([ok], None, None), 0)
        self.assertEqual(json.dumps(bad.as_json()),
                         '{"name": "b", "ok": false, "detail": "d", "fix": "f", "exit": 78}')

    def test_a_signal_death_is_exit_1_never_a_negative_pass_through(self):
        """`sys.exit(-6)` is 250: outside the closed set (0, 1, 2, 78)."""
        ok = checks.Result("a", True, "")
        self.assertEqual(doctor.exit_code([ok], {"exit": -6}, None), 1)
        self.assertEqual(doctor.exit_code([ok], {"exit": -11}, None), 1)

    def test_a_binary_killed_by_a_signal_is_said_with_its_number(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = self._project(tmp, "#!/bin/sh\nkill -ABRT $$\n")
            (project / paths.BINARY).chmod(0o755)
            app, error = doctor._run_app(project, [])
            self.assertEqual(
                error.sentence(),
                "m0: bin/server --doctor died of signal 6 (m0 build)",
            )
            self.assertEqual(doctor.exit_code([], app, error), 1)

    def _project(self, tmp, server):
        project = Path(tmp)
        (project / "src").mkdir()
        (project / "bin").mkdir()
        (project / paths.BINARY).write_text(server)
        return project

    def test_a_binary_that_serves_instead_of_answering_is_stopped_with_its_children(self):
        """An application whose `main` never reaches `serve` ignores
        `--doctor` and serves: the doctor used to wait on it for ever. It is
        ended at `APP_SECONDS` with everything it forked, and the verdict is
        exit 1, the tool m0 ran failing, in one line."""
        with tempfile.TemporaryDirectory() as tmp:
            project = self._project(
                tmp, "#!/bin/sh\nsleep 60 &\necho $! > forked\nsleep 60\n")
            (project / paths.BINARY).chmod(0o755)
            saved = doctor.APP_SECONDS
            doctor.APP_SECONDS = 0.5
            t0 = time.time()
            try:
                app, error = doctor._run_app(project, [])
            finally:
                doctor.APP_SECONDS = saved
            self.assertLess(time.time() - t0, 10)
            self.assertIsNone(app)
            self.assertEqual(error.exit, 1)
            self.assertEqual(
                error.sentence(),
                "m0: bin/server --doctor did not finish within 0.5 s and was stopped "
                "(a main that reaches m0_host's serve answers at once; m0 build)",
            )
            self.assertEqual(doctor.exit_code([], app, error), 1)
            forked = (project / "forked").read_text().strip()
            for _ in range(40):
                gone = subprocess.run(["ps", "-o", "stat=", "-p", forked],
                                      capture_output=True, text=True)
                if gone.returncode != 0 or gone.stdout.strip().startswith("Z"):
                    break
                time.sleep(0.05)
            else:
                self.fail(f"the binary's child {forked} outlived the doctor")

    def test_a_binary_that_cannot_be_run_is_said_not_raised(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = self._project(tmp, "not a program")
            app, error = doctor._run_app(project, [])
            self.assertIsNone(app)
            self.assertEqual(error.exit, 1)
            self.assertTrue(
                error.sentence().startswith("m0: bin/server could not be run: "),
                error.sentence())

    def test_staleness_skips_an_editors_lock_file(self):
        """`.#views.mojo` is a symlink to nothing: stat-ing it raised, and
        the doctor ended in a traceback while the file was open."""
        with tempfile.TemporaryDirectory() as tmp:
            project = self._project(tmp, "built")
            binary = project / paths.BINARY
            source = project / "src" / "views.mojo"
            source.write_text("def f(): pass")
            os.utime(source, (1000, 1000))
            os.symlink("user@host.1234:1700000000", project / "src" / ".#views.mojo")
            self.assertFalse(doctor._stale(project, binary))
            os.utime(source, (binary.stat().st_mtime + 10,) * 2)
            self.assertTrue(doctor._stale(project, binary))


class Scaffold(unittest.TestCase):
    def _new(self, target):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(cli.main(["new", str(target)]), 0)

    def test_a_fresh_scaffold_matches_and_an_edit_is_named_not_rewritten(self):
        """The upgrade path: nothing rewrites a project's files, so the
        doctor says which of the scaffold's own differ from what this m0
        writes. A file the application removed, and its README and
        pyproject, are not compared."""
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "corner-shop"
            self._new(target)
            present, differ = doctor.scaffold_drift(target)
            self.assertEqual(differ, [])
            self.assertIn("deploy/Dockerfile", present)
            self.assertIn(".github/workflows/test.yml", present)
            self.assertNotIn("README.md", present)
            self.assertNotIn("pyproject.toml", present)

            dockerfile = target / "deploy" / "Dockerfile"
            edited = dockerfile.read_text() + "\n# the application's own\n"
            dockerfile.write_text(edited)
            (target / "deploy" / "fly.toml").unlink()
            (target / "README.md").write_text("mine")
            present, differ = doctor.scaffold_drift(target)
            self.assertEqual(differ, ["deploy/Dockerfile"])
            self.assertNotIn("deploy/fly.toml", present)
            self.assertEqual(dockerfile.read_text(), edited)

            out = io.StringIO()
            old = os.getcwd()
            os.chdir(target)
            try:
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                    cli.main(["doctor"])
            finally:
                os.chdir(old)
            self.assertIn(
                f"     scaffold: deploy/Dockerfile differs from what m0 {checks.m0_version()} "
                "writes (an edit, or an older m0's file; `uv run m0 new /tmp/corner-shop` "
                "writes this m0's to compare)",
                out.getvalue(),
            )

    def test_the_name_is_the_projects_not_the_directorys(self):
        """A project moved to another directory keeps the name `m0 new` wrote
        into its files, which is the one its pyproject names."""
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "corner-shop"
            self._new(target)
            moved = target.rename(Path(tmp) / "elsewhere")
            self.assertEqual(doctor.scaffold_drift(moved)[1], [])


class Build(unittest.TestCase):
    def test_a_second_build_waits_for_the_first_and_says_so(self):
        """Every build stages at the same paths, so two at once could rename
        each other's half-written output into place."""
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            order = []

            def second():
                with build.one_at_a_time(project):
                    order.append("second")

            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                with build.one_at_a_time(project):
                    order.append("first")
                    waiter = threading.Thread(target=second)
                    waiter.start()
                    time.sleep(0.3)
                    order.append("first done")
                waiter.join(5)
            self.assertEqual(order, ["first", "first done", "second"])
            self.assertIn("m0: another build of this project is running; waiting for it",
                          err.getvalue())

    def test_a_killed_build_leaves_no_lock_behind(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            (project / "bin").mkdir()
            holder = subprocess.Popen(
                [sys.executable, "-c",
                 "import fcntl, sys, time\n"
                 "f = open(sys.argv[1], 'a')\n"
                 "fcntl.flock(f, fcntl.LOCK_EX)\n"
                 "print('held', flush=True)\n"
                 "time.sleep(60)\n",
                 str(project / paths.BUILD_LOCK)],
                stdout=subprocess.PIPE)
            holder.stdout.readline()
            holder.kill()
            holder.wait()
            holder.stdout.close()
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                with build.one_at_a_time(project):
                    pass
            self.assertEqual(err.getvalue(), "")


class CommandLine(unittest.TestCase):
    def _exit(self, argv):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as caught:
            cli.main(argv)
        return caught.exception.code, err.getvalue()

    def test_release_native_is_2_and_names_the_baseline(self):
        code, said = self._exit(["build", "--release", "--target-cpu", "native"])
        self.assertEqual(code, 2)
        self.assertIn(build.baseline_cpu(), said)

    def test_the_set_is_closed(self):
        # `dev` and `image` exist since 0.1.0's third pull request; what is
        # closed about them is everything that is not theirs: a host flag
        # without the `--` that hands it over, a deploy, a push, a port.
        for argv in (["dev", "--port", "8080"], ["dev", "--watch", "x"],
                     ["image", "--push"], ["image", "--deploy"], ["image", "x"],
                     ["deploy"], ["watch"],
                     ["new", "x", "--ui", "htmx"],
                     ["new", "x", "--template", "chat"], ["new", "x", "--live"],
                     ["build", "-o", "x"], ["build", "--rel"],
                     ["build", "--", "x"], ["include", "--", "x"],
                     ["test", "--", "x"], ["check", "src/views.mojo"],
                     ["check", "--json"], []):
            self.assertEqual(self._exit(argv)[0], 2, argv)

    def test_an_image_for_native_is_2(self):
        code, said = self._exit(["image", "--target-cpu", "native"])
        self.assertEqual(code, 2)
        self.assertIn("never compiles for the machine that builds", said)


class Image(unittest.TestCase):
    def test_the_default_tag_is_the_project_name_not_the_directory(self):
        """A clone under `Shop` of a project named `corner-shop` must tag
        `corner-shop`: docker refuses an uppercase repository name."""
        calls = []
        saved = image._docker
        image._docker = lambda argv, project: calls.append(argv) or 0
        try:
            with tempfile.TemporaryDirectory() as tmp:
                project = Path(tmp) / "Shop"
                (project / "src").mkdir(parents=True)
                (project / "src" / "server.mojo").write_text("")
                (project / "pyproject.toml").write_text('[project]\nname = "corner-shop"\n')
                args = type("A", (), {"project": project, "tag": None,
                                      "target_cpu": None, "host_args": []})()
                self.assertEqual(image.run(args), 0)
                self.assertEqual(calls[0][calls[0].index("-t") + 1], "corner-shop")
                self.assertEqual(calls[1][-2], "corner-shop")
                (project / "pyproject.toml").unlink()
                calls.clear()
                self.assertEqual(image.run(args), 0)
                self.assertEqual(calls[0][calls[0].index("-t") + 1], "Shop")
                args.tag = "mine"
                calls.clear()
                image.run(args)
                self.assertEqual(calls[0][calls[0].index("-t") + 1], "mine")
        finally:
            image._docker = saved

    def test_the_docker_command_line(self):
        self.assertEqual(
            image.build_argv("shop", None, []),
            ["docker", "build", "-f", "deploy/Dockerfile", "-t", "shop", "."])
        self.assertEqual(
            image.build_argv("shop:1", "x86-64-v3", ["--platform", "linux/amd64"]),
            ["docker", "build", "-f", "deploy/Dockerfile", "-t", "shop:1",
             "--build-arg", "TARGET_CPU=x86-64-v3", "--platform", "linux/amd64", "."])
        self.assertEqual(
            image.about_argv("shop"),
            ["docker", "run", "--rm", "--entrypoint", "cat", "shop", "/app/about.json"])

    def test_no_project_is_78_and_runs_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            err = io.StringIO()
            old = os.getcwd()
            os.chdir(tmp)
            try:
                with contextlib.redirect_stderr(err):
                    code = cli.main(["image"])
            finally:
                os.chdir(old)
        self.assertEqual(code, 78)
        self.assertIn("there is no src/server.mojo", err.getvalue())


class Dev(unittest.TestCase):
    def test_a_rebuild_is_preflighted_and_a_refusal_keeps_the_old_server(self):
        """`uv add --dev 'm0==X'` edits the watched `pyproject.toml`; the
        rebuild must not run the new framework on the old mojo. The check
        flips to failing after the first build: the second build is not
        attempted, the old server is neither stopped nor replaced, and the
        refusal's sentence is printed."""
        class Server:
            pid = 4242
            returncode = None

            def poll(self):
                return None

            def kill(self):
                pass

        verdicts = [None, checks.Result("mojo-gated", False, "moved", "uv add x")]
        snaps = iter([{"a": 1}, {"a": 2}, {"a": 2}])
        builds, started, stopped, sleeps = [], [], [], []

        def sleep(_):
            sleeps.append(1)
            if len(sleeps) > 2:
                raise KeyboardInterrupt

        saved = (dev.checks.preflight, dev.build.build, dev.snapshot, dev.start,
                 dev.stop, dev.finish, dev.time.sleep)
        dev.checks.preflight = lambda project, *a, **k: verdicts.pop(0) if verdicts else None
        dev.build.build = lambda project, *a: builds.append(1) or 0
        dev.snapshot = lambda project: next(snaps)
        dev.start = lambda project, host: started.append(1) or Server()
        dev.stop = lambda server, *a: stopped.append(1)
        dev.finish = lambda server, *a: None
        dev.time.sleep = sleep
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err):
                code = dev.run(type("A", (), {"project": Path("."), "host_args": []})())
        finally:
            (dev.checks.preflight, dev.build.build, dev.snapshot, dev.start,
             dev.stop, dev.finish, dev.time.sleep) = saved
        self.assertEqual(code, 0)
        # The start-up preflight passed; the rebuild's was refused.
        self.assertEqual(builds, [1], "the refused rebuild still compiled")
        self.assertEqual((started, stopped), ([1], []))
        self.assertIn("m0: moved (uv add x)\n", err.getvalue())
        self.assertIn("pid 4242 is still serving the last good build", err.getvalue())

    def test_a_snapshot_sees_an_edit_a_new_file_and_pyproject_and_nothing_else(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            (project / "src" / "deep").mkdir(parents=True)
            (project / "bin").mkdir()
            (project / "src" / "server.mojo").write_text("a")
            (project / "pyproject.toml").write_text("p")
            first = dev.snapshot(project)
            self.assertEqual(dev.snapshot(project), first)

            (project / "bin" / "server").write_text("built")
            (project / "README.md").write_text("prose")
            (project / "src" / ".server.mojo.swp").write_text("vim")
            self.assertEqual(dev.snapshot(project), first)

            (project / "src" / "server.mojo").write_text("ab")
            second = dev.snapshot(project)
            self.assertNotEqual(second, first)
            (project / "src" / "deep" / "more.mojo").write_text("n")
            third = dev.snapshot(project)
            self.assertNotEqual(third, second)
            (project / "pyproject.toml").write_text("pq")
            fourth = dev.snapshot(project)
            self.assertNotEqual(fourth, third)
            (project / "src" / "deep" / "more.mojo").unlink()
            self.assertNotEqual(dev.snapshot(project), fourth)

    def _child(self, body):
        child = subprocess.Popen([sys.executable, "-c", body], stdout=subprocess.PIPE)
        child.stdout.readline()  # its handlers are installed
        return child

    def test_stop_waits_for_the_pid_to_be_gone(self):
        child = self._child(
            "import signal, sys, time\n"
            "signal.signal(signal.SIGTERM, lambda *a: (time.sleep(0.3), sys.exit(0)))\n"
            "print('up', flush=True)\n"
            "time.sleep(60)\n")
        killed = dev.stop(child, wait=5)
        self.assertFalse(killed)
        self.assertEqual(child.poll(), 0)

    def test_a_server_that_ignores_sigterm_is_killed_and_named(self):
        child = self._child(
            "import signal, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "print('up', flush=True)\n"
            "time.sleep(60)\n")
        err = io.StringIO()
        t0 = time.time()
        with contextlib.redirect_stderr(err):
            killed = dev.stop(child, wait=0.5)
        self.assertTrue(killed)
        self.assertLess(time.time() - t0, 5)
        self.assertEqual(child.poll(), -signal.SIGKILL)
        self.assertIn(f"pid {child.pid} did not exit within 0.5 s of SIGTERM; sent SIGKILL",
                      err.getvalue())

    def test_a_second_interrupt_during_the_drain_kills_and_says_so(self):
        """A second Ctrl-C while the server drains used to escape as a
        traceback, with `run`'s `finally` SIGKILLing the server unannounced."""
        child = self._child(
            "import signal, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "print('up', flush=True)\n"
            "time.sleep(60)\n")

        def interrupt(signum, frame):
            raise KeyboardInterrupt

        previous = signal.signal(signal.SIGALRM, interrupt)
        err = io.StringIO()
        t0 = time.time()
        try:
            signal.setitimer(signal.ITIMER_REAL, 0.3)
            with contextlib.redirect_stderr(err):
                dev.finish(child, wait=5)
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous)
        self.assertLess(time.time() - t0, 3)
        self.assertEqual(child.poll(), -signal.SIGKILL)
        self.assertIn(f"pid {child.pid} sent SIGKILL: interrupted again while it drained",
                      err.getvalue())
        child.stdout.close()

    def test_the_wait_is_the_drain_plus_one(self):
        self.assertEqual(dev.STOP_SECONDS, 6.0)

    def test_baselines_are_build_serves(self):
        self.assertEqual(build.baseline_cpu("darwin", "arm64"), "apple-m1")
        self.assertEqual(build.baseline_cpu("linux", "aarch64"), "generic")
        self.assertEqual(build.baseline_cpu("linux", "x86_64"), "x86-64-v2")


class New(unittest.TestCase):
    def _new(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(["new"] + argv)
        return code, out.getvalue(), err.getvalue()

    def test_a_name_that_cannot_be_three_things_at_once_is_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            for bad in ("Shop", "9lives", "my_app", "x.y", "a" * 41, "caf\u00e9", "shop-", "a-"):
                code, _, err = self._new([os.path.join(tmp, bad)])
                self.assertEqual(code, 2, bad)
                self.assertEqual(
                    err,
                    f"m0 new: '{bad}' is not a usable name (lowercase letters, "
                    "digits and hyphens, starting with a letter and ending with a "
                    "letter or digit, at most 40)\n",
                )
                self.assertFalse(os.path.exists(os.path.join(tmp, bad)))

    def test_a_name_the_scaffold_requires_is_2(self):
        """`m0 new mojo` wrote `name = "mojo"` beside `"mojo==X"`: a project
        requiring itself."""
        self.assertTrue({"m0", "mojo", "max-core"} <= new.pinned_names())
        with tempfile.TemporaryDirectory() as tmp:
            for bad in ("m0", "mojo", "max-core", "mojo-compiler"):
                code, _, err = self._new([os.path.join(tmp, bad)])
                self.assertEqual(code, 2, bad)
                self.assertEqual(
                    err,
                    f"m0 new: '{bad}' is the name of a package the project requires, "
                    "and a project cannot depend on itself (choose another name)\n",
                )
                self.assertFalse(os.path.exists(os.path.join(tmp, bad)))

    def test_a_directory_holding_only_git_is_scaffolded_and_git_untouched(self):
        """`mkdir shop && cd shop && git init && m0 new .` was refused with
        "empty it", which taken literally deletes the repository."""
        here = os.getcwd()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                for dot in (True, False):
                    target = Path(tmp) / ("corner-dot" if dot else "corner-named")
                    (target / ".git").mkdir(parents=True)
                    (target / ".git" / "HEAD").write_text("ref: refs/heads/main\n")
                    if dot:
                        os.chdir(target)
                    code, _, err = self._new(["." if dot else str(target)])
                    self.assertEqual((code, err), (0, ""), dot)
                    self.assertTrue((target / "src" / "server.mojo").is_file(), dot)
                    self.assertEqual(
                        (target / ".git" / "HEAD").read_text(), "ref: refs/heads/main\n")
                    self.assertEqual(os.listdir(target / ".git"), ["HEAD"])
                other = Path(tmp) / "corner-other"
                other.mkdir()
                (other / ".git").mkdir()
                (other / "keep").write_text("mine")
                os.chdir(other)
                code, _, _ = self._new(["."])
                self.assertEqual(code, 2)
        finally:
            os.chdir(here)

    def test_a_directory_with_something_in_it_is_2_and_untouched(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "shop"
            target.mkdir()
            (target / "keep").write_text("mine")
            code, _, err = self._new([str(target)])
            self.assertEqual(code, 2)
            self.assertEqual(
                err,
                f"m0 new: {target} exists and is not empty "
                "(choose another name, or empty it)\n",
            )
            self.assertEqual(sorted(os.listdir(target)), ["keep"])

    def test_dot_writes_the_empty_current_directory_named_for_it(self):
        """`m0 new .`: every agent run wrote `./NAME` and moved the files up
        a level; this writes where it stands, prints no `cd`, and refuses a
        directory with something in it or a name that is not usable."""
        here = os.getcwd()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                target = Path(tmp) / "corner-here"
                target.mkdir()
                os.chdir(target)
                code, out, err = self._new([".", "--template", "board"])
                self.assertEqual((code, err), (0, ""))
                wrote = sorted(
                    str(p.relative_to(target)) for p in target.rglob("*") if p.is_file()
                )
                self.assertEqual(wrote, new.written_paths("board"))
                self.assertIn('name = "corner-here"', (target / "pyproject.toml").read_text())
                self.assertIn("m0: wrote the current directory as corner-here", out)
                self.assertNotIn("    cd ", out)

                code, _, err = self._new(["."])
                self.assertEqual(code, 2)
                self.assertEqual(
                    err,
                    "m0 new: the current directory is not empty "
                    "(empty it, or name a new directory)\n",
                )

                bad = Path(tmp) / "My_App"
                bad.mkdir()
                os.chdir(bad)
                code, _, err = self._new(["."])
                self.assertEqual(code, 2)
                self.assertTrue(err.startswith(
                    "m0 new: the current directory's name 'My_App' is not a usable name"), err)
                self.assertEqual(os.listdir(bad), [])
        finally:
            os.chdir(here)

    def test_the_next_command_serves_this_machine_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out, _ = self._new([str(Path(tmp) / "corner-shop")])
            self.assertEqual(code, 0)
            self.assertIn("    uv run m0 build && bin/server --host 127.0.0.1 --port 8080\n", out)

    def test_the_top_level_help_names_every_template_with_its_line(self):
        """`m0 --help` is where the agent runs chose: every run without a
        skill ran it, then `m0 new .` before it knew a template's name, took
        the default, and wrote its application twice."""
        lines = cli._parser().format_help().splitlines()
        at = lines.index("templates, for `m0 new NAME --template T`:")
        listed = [ln.split(None, 1) for ln in lines[at + 1:] if ln.strip()]
        self.assertEqual([name for name, _ in listed], list(new.TEMPLATES))
        for name, about in listed:
            self.assertTrue(about.startswith(new.ABOUT[name]), name)
        self.assertIn("(the default)", dict(listed)[new.DEFAULT])

    def test_a_default_taken_is_said_with_the_others_and_a_choice_is_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out, _ = self._new([str(Path(tmp) / "corner-shop")])
            self.assertEqual(code, 0)
            self.assertIn(f"(template: {new.DEFAULT}, the default)\n", out)
            for name in new.TEMPLATES:
                self.assertEqual(new.ABOUT[name] in out, name != new.DEFAULT, name)
            for chosen in (new.DEFAULT, "board"):
                code, out, _ = self._new(
                    [str(Path(tmp) / f"corner-{chosen}"), "--template", chosen])
                self.assertEqual(code, 0)
                self.assertIn(f"(template: {chosen})\n", out)
                for name in new.TEMPLATES:
                    self.assertNotIn(new.ABOUT[name], out, (chosen, name))

    def test_a_renamed_template_writes_the_new_one_and_says_so(self):
        """`live` became `producer` (DECISIONS D74). The old name still
        writes the template until the release it names, says the new name
        and that release on stderr, and appears in neither the help nor the
        usage."""
        self.assertEqual(new.RENAMED, {"live": ("producer", "0.17.0")})
        for old, (current, until) in new.RENAMED.items():
            self.assertNotIn(old, new.TEMPLATES)
            self.assertIn(current, new.TEMPLATES)
            with tempfile.TemporaryDirectory() as tmp:
                was = Path(tmp) / "corner-was"
                code, out, err = self._new([str(was), "--template", old])
                self.assertEqual(code, 0)
                self.assertIn(f"(template: {current})\n", out)
                self.assertIn(f"the `{old}` template is now `{current}`; "
                              f"m0 {until} drops `--template {old}`", err)
                now = Path(tmp) / "corner-now"
                self.assertEqual(self._new([str(now), "--template", current])[0], 0)
                self.assertEqual(
                    sorted(str(p.relative_to(was)) for p in was.rglob("*")),
                    sorted(str(p.relative_to(now)) for p in now.rglob("*")))
        said = io.StringIO()
        with contextlib.redirect_stdout(said), self.assertRaises(SystemExit):
            cli.main(["new", "--help"])
        new_help = said.getvalue()
        self.assertIn("--template {" + ",".join(new.TEMPLATES) + "}", new_help)
        for text in (cli._parser().format_help(), new_help):
            for old in new.RENAMED:
                self.assertNotIn(f"{old}:", text)
                self.assertNotIn(f",{old}", text)
                self.assertNotIn(f"{{{old},", text)

    def test_an_old_template_name_is_gone_by_the_release_that_drops_it(self):
        """The notice and the changelog name a release; the version bump
        that reaches it fails here until the old name is out of
        `new.RENAMED`, so the promise cannot lapse quietly."""
        def release(v):
            return tuple(int(n) for n in v.split("+")[0].split(".")[:3])
        for old, (current, until) in new.RENAMED.items():
            self.assertLess(
                release(m0.__version__), release(until),
                f"m0 {m0.__version__} is the release that drops `--template {old}`: "
                f"take it out of new.RENAMED and say so in the changelog")

    def test_a_failing_early_check_is_said_and_new_still_exits_0(self):
        """`new` runs before a venv exists, so it asks only what it can --
        and a machine with no C compiler still gets its application."""
        listed = list(checks.CHECKS)
        no_cc = checks.Result("c-compiler", False, "there is no cc here", "install one")
        never = checks.Result("mojo-installed", False, "NOT ASKED", "NOT ASKED")
        checks.CHECKS[:] = [
            (name, (lambda project, r=no_cc: r) if name == "c-compiler"
             else (lambda project, r=never: r) if name == "mojo-installed" else check)
            for name, check in listed
        ]
        try:
            with tempfile.TemporaryDirectory() as tmp:
                code, out, err = self._new([os.path.join(tmp, "shop")])
        finally:
            checks.CHECKS[:] = listed
        self.assertEqual((code, err), (0, ""))
        self.assertIn("before `m0 build`:\n    there is no cc here (install one)\n", out)
        self.assertNotIn("NOT ASKED", out)

    def test_dot_files_are_stored_without_their_dot(self):
        self.assertEqual(str(new.target_path("dot-gitignore")), ".gitignore")
        self.assertEqual(
            str(new.target_path("dot-github/workflows/test.yml")),
            os.path.join(".github", "workflows", "test.yml"),
        )
        self.assertEqual(str(new.target_path("src/dot-matrix.mojo")),
                         os.path.join("src", ".matrix.mojo"))

    def test_every_manifest_name_is_a_file_this_wheel_carries(self):
        root = paths.PACKAGE / "templates"
        self.assertEqual(sorted(new.MANIFEST), sorted(new.TEMPLATES))
        for name in new.COMMON:
            self.assertTrue((root / "_common" / name).is_file(), name)
        for template, names in new.MANIFEST.items():
            for name in names:
                self.assertTrue((root / template / name).is_file(), (template, name))

    def test_every_template_writes_its_manifest_and_leaves_no_token(self):
        for template in new.TEMPLATES:
            with tempfile.TemporaryDirectory() as tmp:
                target = Path(tmp) / "corner-shop"
                code, out, err = self._new([str(target), "--template", template])
                self.assertEqual((code, err), (0, ""))
                wrote = sorted(
                    str(p.relative_to(target)) for p in target.rglob("*") if p.is_file()
                )
                self.assertEqual(wrote, new.written_paths(template))
                for path in wrote:
                    self.assertNotIn("__M0_", (target / path).read_text(), path)
                self.assertTrue(os.access(target / "smoke.sh", os.X_OK))
                self.assertIn("uv sync", out)
                # `auth` refuses to start without its two variables, so the
                # next commands say how to set them; the others need none.
                self.assertEqual("APP_KEY" in out, template == "auth", template)
                pins = (target / "pyproject.toml").read_text()
                self.assertIn(f'"m0=={checks.m0_version()}"', pins)
                self.assertIn(f'"mojo=={paths.build_info()["gated_mojo"][0]}"', pins)
                self.assertIn('name = "corner-shop"', pins)

    def test_the_deploy_states_secure_and_the_image_leaves_it_to_the_platform(self):
        """A deployed login's session cookie is `Secure` without anyone
        remembering to say so, and nothing guesses it anywhere else.

        Every template's `deploy/fly.toml` states the login's `SECURE` as 1
        beside `force_https` -- a `views` or `producer` app that adds a login
        later has it already -- under the prefix the `auth` template's
        login reads. The image states none: a platform that says nothing is
        then refused by the login (exit 78, naming it), never served in
        clear, and a local `docker run` over http:// can say 0. The printed
        `export` says 0 too, for the first run on http://localhost."""
        import re

        def table(text, name):
            # `key = value` lines of one `[name]` table, values as written:
            # enough for the scaffold's own fly.toml, and no tomllib, which
            # the 3.10 this wheel supports does not have.
            got, inside = {}, False
            for line in text.splitlines():
                s = line.strip()
                if s.startswith("["):
                    inside = s == "[%s]" % name
                elif inside and "=" in s and not s.startswith("#"):
                    key, value = s.split("=", 1)
                    got[key.strip()] = value.strip()
            return got

        with tempfile.TemporaryDirectory() as tmp:
            auth = Path(tmp) / "corner-auth"
            code, out, err = self._new([str(auth), "--template", "auth"])
            self.assertEqual((code, err), (0, ""))
            views = (auth / "src" / "views.mojo").read_text()
            prefix = re.search(r'^comptime LOGIN_ENV = "([A-Z][A-Z0-9_]*)"$', views, re.M)
            self.assertIsNotNone(prefix, "the auth template names no LOGIN_ENV")
            secure = prefix.group(1) + "_SECURE"
            self.assertIn(f" {secure}=0", out)
            for template in new.TEMPLATES:
                target = Path(tmp) / f"corner-{template}-deploy"
                code, _, err = self._new([str(target), "--template", template])
                self.assertEqual((code, err), (0, ""))
                fly = (target / "deploy" / "fly.toml").read_text()
                self.assertEqual(table(fly, "http_service").get("force_https"), "true", template)
                self.assertEqual(table(fly, "env").get(secure), '"1"', template)
                image = (target / "deploy" / "Dockerfile").read_text()
                self.assertFalse("_SECURE" in image, f"{template}: the image states a SECURE")


class ShippedScripts(unittest.TestCase):
    """`relocate.py` and `bundle_artifact.py` run on a user's `m0 build
    --release`: a failed rpath add or signature must fail the build, not
    ship a binary that cannot load."""

    SCRIPTS = Path(__file__).resolve().parents[3] / "scripts"

    def setUp(self):
        if not (self.SCRIPTS / "relocate.py").is_file():
            self.skipTest("the repository's scripts/ is not beside this test")
        sys.path.insert(0, str(self.SCRIPTS))
        self.addCleanup(sys.path.remove, str(self.SCRIPTS))

    def _stub(self, module, fail, rpaths_after):
        ran = []

        def sh(*cmd, check=True):
            ran.append(cmd)
            if check and any(word in cmd for word in fail):
                raise SystemExit("stub: " + " ".join(cmd))
            return ""

        saved = (module.sh, module.macho_info)
        module.sh = sh
        module.macho_info = lambda path: (list(rpaths_after), [], None)
        self.addCleanup(lambda: (setattr(module, "sh", saved[0]),
                                 setattr(module, "macho_info", saved[1])))
        return ran

    def test_relocate_fails_when_add_rpath_or_codesign_fails(self):
        import relocate

        for word in ("-add_rpath", "codesign"):
            self._stub(relocate, (word,), [])
            with self.assertRaises(SystemExit, msg=word):
                relocate.relocate_macho("x", None, ["@loader_path"])

    def test_relocate_requires_every_wanted_rpath_after(self):
        import relocate

        self._stub(relocate, (), [])
        with self.assertRaises(SystemExit) as caught:
            relocate.relocate_macho("x", None, ["@loader_path"])
        self.assertIn("lacks the search paths", str(caught.exception))
        self._stub(relocate, (), ["@loader_path"])
        self.assertEqual(relocate.relocate_macho("x", None, ["@loader_path"]),
                         ["@loader_path"])

    def test_bundle_fails_when_add_rpath_or_codesign_fails(self):
        import bundle_artifact

        for word in ("-add_rpath", "codesign"):
            self._stub(bundle_artifact, (word,), [])
            with self.assertRaises(SystemExit, msg=word):
                bundle_artifact.ensure_self_relative("x", ["@loader_path"])

    def test_bundle_requires_every_wanted_rpath_after(self):
        import bundle_artifact

        self._stub(bundle_artifact, (), [])
        with self.assertRaises(SystemExit) as caught:
            bundle_artifact.ensure_self_relative("x", ["@loader_path"])
        self.assertIn("lacks the search paths", str(caught.exception))
        self._stub(bundle_artifact, (), ["@loader_path"])
        bundle_artifact.ensure_self_relative("x", ["@loader_path"])


if __name__ == "__main__":
    unittest.main()
