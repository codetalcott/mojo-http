#!/bin/bash
# unotes for the 2026-12-31 layer soak, on the packages as published: m0 0.18.0
# and mojo 1.3.0 from PyPI. A scratch clone of the owner's checkout at dcca2c6
# (cloned by hand first: git clone ~/projects/unotes /tmp/soak/unotes, with
# data/notes.sqlite and data/theme-map.md copied in: the corpus is the owner's,
# untracked, and stays on this machine). The server package is renamed by the
# 1.19.0 changelog's one-liner, and the two pins move. Then it is built,
# doctored, tested and smoked before the soak.
set -u
cd /tmp/soak/unotes || exit 1
git log -1 --format='checkout %h %s'
grep -rl --include='*.mojo' --exclude-dir=.venv lightbug_http . | xargs perl -pi -e 's/\blightbug_http\b/m0_server/g'
perl -pi -e 's/"mojo==1\.1\.0"/"mojo==1.3.0"/; s/"m0==0\.12\.0"/"m0==0.18.0"/' pyproject.toml
git status --short
grep -n '"mojo==\|"m0==' pyproject.toml
uv lock 2>&1 | tail -1
uv sync 2>&1 | tail -2
uv run m0 --version
grep -A8 '^name = "m0"$' uv.lock | grep -o 'sha256:[0-9a-f]*'
t0=$(date +%s); uv run m0 build > /tmp/soak/unotes-build.log 2>&1
echo "build exit=$? $(( $(date +%s) - t0 ))s warnings=$(grep -c 'warning:' /tmp/soak/unotes-build.log)"
grep -m5 'error:' /tmp/soak/unotes-build.log
export UNOTES_NOTES="$PWD/data/notes.sqlite" UNOTES_THEMES="$PWD/data/theme-map.md"
export UNOTES_PASSWORD=soak-pass UNOTES_SECURE=0 UNOTES_KEY="$(openssl rand -hex 32)"
uv run m0 doctor --json > /tmp/soak/unotes-doctor.json 2>/tmp/soak/unotes-doctor.err
echo "doctor exit=$? $(python3 -c 'import json; d=json.load(open("/tmp/soak/unotes-doctor.json")); print("framework", d.get("versions", {}).get("framework"), "checks", [(c.get("name"), c.get("ok", c.get("status"))) for c in d.get("checks", [])][:20])' 2>&1)"
uv run m0 test 2>&1 | tail -3; echo "m0 test exit=${PIPESTATUS[0]}"
sh ./smoke.sh 2>&1 | tail -3; echo "smoke exit=${PIPESTATUS[0]}"
