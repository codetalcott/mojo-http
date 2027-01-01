#!/bin/bash
# The 2026-12-31 soak's six rows, one app's at a time: soak_rows.sh APP, where
# APP is transcripts, bakerydemo, color-separation or textshelf. The server is
# m0serve 1.21.0 as published, run from each app's own venv. Same driver, same
# populations, same durations and churn cadences as 2026-12-08, and every
# server at --max-keepalive-requests 100, under the driver's 120 requests a
# connection, so each burst crosses the cap. SECS=N shortens every row, for a
# rehearsal. soak_night.sh runs it, each app right after its capture.
#
# textshelf's DATABASE_URL carries NO password: libpq reads ~/.pgpass for
# the `postgres` role.
cd "$(dirname "$0")/../../.."
OUT=${OUT:-./bin/soak-out}
APP=$1
mkdir -p "$OUT"
rows=0; bad=0
row() {  # name venv url-port seconds extra-driver-args... -- serve command words
  local name=$1 venv=$2 port=$3 secs=${SECS:-$4}; shift 4
  [ "${name%%_*}" = "$APP" ] || return 0
  rows=$((rows + 1))
  local args=(); while [ "$1" != "--" ]; do args+=("$1"); shift; done; shift
  echo "=== $name start $(date +%H:%M:%S)"
  PATH="$venv/.venv/bin:$PATH" python3 scripts/soak.py --manifest "scripts/soak_manifests/${name%%_*}.json" \
    --url "http://127.0.0.1:$port" --seconds "$secs" --log "$OUT/$name.log" "${args[@]}" \
    --serve "$*" > "$OUT/$name.out" 2>&1
  local rc=$?; [ $rc = 0 ] || bad=$((bad + 1))
  echo "=== $name exit=$rc $(date +%H:%M:%S)"; tail -3 "$OUT/$name.out" | cut -c1-160
  sleep 5
}
row transcripts_wsgi_pool8_churn /tmp/soak/transcripts 8501 150 --capture /tmp/soak/transcripts-gunicorn.json --churn-every "${CHURN:-60}" --cwd /tmp/soak/transcripts -- \
  /tmp/soak/transcripts/.venv/bin/m0serve transcript_manager.wsgi --app-dir src --port 8501 --metrics --max-keepalive-requests 100
row bakerydemo_wsgi_pool8_churn /tmp/soak/bakerydemo 8502 180 --capture /tmp/soak/bakerydemo-gunicorn.json --sessions 4 --churn-every "${CHURN:-75}" --cwd /tmp/soak/bakerydemo -- \
  /tmp/soak/bakerydemo/.venv/bin/m0serve bakerydemo.wsgi --app-dir /tmp/soak/bakerydemo --port 8502 --metrics --max-keepalive-requests 100
row color-separation_wsgi_pool8_uploads_churn /tmp/soak/color-separation 8503 120 --capture /tmp/soak/cs-gunicorn.json --churn-every "${CHURN:-60}" --cwd /tmp/soak/color-separation -- \
  /tmp/soak/color-separation/.venv/bin/m0serve halftone_studio.wsgi --max-body 64m --port 8503 --metrics --max-keepalive-requests 100
row color-separation_asgi_executor /tmp/soak/color-separation 8504 90 --capture /tmp/soak/cs-uvicorn.json --cwd /tmp/soak/color-separation -- \
  /tmp/soak/color-separation/.venv/bin/m0serve halftone_studio.asgi --max-body 64m --port 8504 --metrics --max-keepalive-requests 100
export DATABASE_URL="postgres://postgres@localhost:5432/textshelf_soak" DJANGO_SETTINGS_MODULE=config.settings.local
row textshelf_asgi_executor_churn /tmp/soak/textshelf 8505 180 --capture /tmp/soak/textshelf-daphne.json --sessions 3 --churn-every "${CHURN:-90}" --cwd /tmp/soak/textshelf -- \
  /tmp/soak/textshelf/.venv/bin/m0serve config.asgi --port 8505 --metrics --max-keepalive-requests 100
row textshelf_wsgi_pool8_no-abandon /tmp/soak/textshelf 8506 60 --capture /tmp/soak/textshelf-daphne.json --sessions 3 --abandon 0 --cwd /tmp/soak/textshelf -- \
  /tmp/soak/textshelf/.venv/bin/m0serve config.wsgi --port 8506 --metrics --max-keepalive-requests 100
echo "$APP: $rows rows, $bad failed"
[ "$rows" -gt 0 ] && [ "$bad" = 0 ]
