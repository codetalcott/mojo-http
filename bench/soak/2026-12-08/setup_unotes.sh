#!/bin/bash
# unotes for the 2026-12-08 layer soak. A scratch clone of the owner's
# checkout at dcca2c6 (cloned by hand first: git clone ~/projects/unotes
# /tmp/soak/unotes, with data/notes.sqlite and data/theme-map.md copied in:
# the corpus is the owner's, untracked, and stays on this machine), and
# `lightbug_http` renamed by the 1.19.0 changelog's one-liner, run verbatim:
#   grep -rl --include='*.mojo' lightbug_http . | xargs perl -pi -e 's/\blightbug_http\b/m0_server/g'
# (src/views.mojo and test/test_views.mojo). Then the application's two pins
# move to mojo==1.2.0 and the m0 wheel cut from this tree, by its path, so no
# cached build of the same version can stand in; the installed framework is
# compared with the tree's, file for file; and the application is built,
# doctored, tested and smoked before the soak.
set -u
TREE=${TREE:-$(cd "$(dirname "$0")/../../.." && pwd)}
WD=/tmp/soak/m0-wheel
rm -rf "$WD"; mkdir -p "$WD"
cd "$TREE" || exit 1
echo "tree $(git log -1 --format='%h %s') dirty=$(git status --porcelain --untracked-files=no | wc -l | tr -d ' ')"
env -u M0_WHEEL_LOCAL uv build --wheel packaging/m0 -o "$WD" 2>&1 | tail -1
W=$(ls "$WD"/m0-*.whl)
echo "wheel $(basename "$W") $(wc -c < "$W" | tr -d ' ') bytes sha256 $(shasum -a 256 "$W" | cut -c1-16)"
cd /tmp/soak/unotes || exit 1
git log -1 --format='checkout %h %s'
git status --short
python3 - "$W" <<'PY'
import re, sys
p = "pyproject.toml"; s = open(p).read()
s = s.replace('"mojo==1.1.0"', '"mojo==1.2.0"')
s = re.sub(r'"m0==[0-9.]+"', '"m0 @ file://%s"' % sys.argv[1], s)
open(p, "w").write(s)
PY
grep -n '"mojo==\|"m0 @' pyproject.toml
uv lock 2>&1 | tail -1
uv sync 2>&1 | tail -2
uv run m0 --version
SP=$(uv run python -c 'import m0, os; print(os.path.dirname(m0.__file__))')
same=0; differ=0
for pair in m0-core/src:m0_core m0-http/src:m0_http m0-http/m0_server:m0_server \
            m0-http/m0_host:m0_host m0-datastar/src:m0_datastar m0-sqlite/src:m0_sqlite \
            m0-postgres/src:m0_postgres; do
  src=${pair%%:*}; dst=${pair##*:}
  if diff -rq -x __pycache__ -x '*.mojoc' "$TREE/packages/$src" "$SP/_mojo/$dst" > /tmp/soak/unotes-fw-$dst.diff 2>&1; then
    same=$((same + 1))
  else
    differ=$((differ + 1)); echo "framework $dst differs from packages/$src:"; head -5 /tmp/soak/unotes-fw-$dst.diff
  fi
done
echo "framework packages identical to the tree: $same, differing: $differ"
t0=$(date +%s); uv run m0 build 2>&1 | tail -3; echo "build exit=${PIPESTATUS[0]} $(( $(date +%s) - t0 ))s"
export UNOTES_NOTES="$PWD/data/notes.sqlite" UNOTES_THEMES="$PWD/data/theme-map.md"
export UNOTES_PASSWORD=soak-pass UNOTES_SECURE=0 UNOTES_KEY="$(openssl rand -hex 32)"
uv run m0 doctor --json > /tmp/soak/unotes-doctor.json 2>/tmp/soak/unotes-doctor.err
echo "doctor exit=$? $(python3 -c 'import json; d=json.load(open("/tmp/soak/unotes-doctor.json")); print("framework", d.get("versions", {}).get("framework"), "checks", [(c.get("name"), c.get("ok", c.get("status"))) for c in d.get("checks", [])][:20])' 2>&1)"
uv run m0 test 2>&1 | tail -3; echo "m0 test exit=${PIPESTATUS[0]}"
sh ./smoke.sh 2>&1 | tail -3; echo "smoke exit=${PIPESTATUS[0]}"
