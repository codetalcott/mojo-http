#!/bin/sh
# Builds the programs run.py and burst.py drive into OUT: ./build.sh OUT, from anywhere.
set -e
out=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$root"
uv run --no-sync poe build-http >/dev/null
K=packages
uv run --no-sync mojo build -O3 -I $K/m0-core -I $K/m0-http -I $K/m0-datastar -I $K/m0-sqlite \
  "$here/m0app/server.mojo" -o "$out/server"
(cd "$here/goapp" && go build -o "$out/goapp" .)
(cd "$here/client" && go build -o "$out/client" .)
(cd "$here/burst" && go build -o "$out/burst" .)
