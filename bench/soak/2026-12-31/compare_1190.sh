#!/bin/bash
# m0serve 1.19.0 against 1.21.0, both as published, alternating on one machine:
# compare_1190.sh transcripts|textshelf. The soak's counts were 17 to 32 % below
# 2026-12-08's, and this says whether the version or the machine was why. The
# driver's own populations, 20 s rows, no restarts, the capture recorded first.
# Run on 2027-01-01 from 00:00; its outputs are in compare-1.19.0/, where a
# name is APP-VERSION-ROW. SECS=N shortens the rows.
set -u
cd "$(dirname "$0")/../../.." || exit 1
H=bench/soak/2026-12-31; APP=$1; SECS=${SECS:-20}; O=${OUT:-./bin/soak-out/compare}; mkdir -p "$O"
for v in 1.19.0 1.21.0; do
  [ -x "$O/$v/m0serve/_bin/m0serve" ] || uv pip install -q --no-deps --python "/tmp/soak/$APP/.venv/bin/python" --target "$O/$v" "m0serve==$v" || exit 1
done
O=$(cd "$O" && pwd)
case $APP in
  transcripts) base=baseline_transcripts.sh; cap=transcripts-gunicorn; port=8511; order="1.19.0 1.21.0 1.21.0 1.19.0 1.19.0 1.21.0"; drive=(); serve="transcript_manager.wsgi --app-dir src" ;;
  textshelf) base=baseline_ts.sh; cap=textshelf-daphne; port=8515; order="1.19.0 1.21.0 1.21.0 1.19.0"; drive=(--sessions 1); serve="config.asgi"
    export DATABASE_URL="postgres://postgres@localhost:5432/textshelf_soak" DJANGO_SETTINGS_MODULE=config.settings.local ;;
  *) echo "usage: $0 transcripts|textshelf"; exit 2 ;;
esac
bash "$H/$base" > "$O/$APP-capture.log" 2>&1
i=0; bad=0
for v in $order; do
  i=$((i + 1)); n="$APP-$(echo "$v" | tr -d .| cut -c1-3)-$i"
  PATH="/tmp/soak/$APP/.venv/bin:$PATH" python3 scripts/soak.py --manifest "scripts/soak_manifests/$APP.json" \
    --url "http://127.0.0.1:$port" --seconds "$SECS" --log "$O/$n.log" --capture "/tmp/soak/$cap.json" ${drive[@]+"${drive[@]}"} --cwd "/tmp/soak/$APP" \
    --serve "$O/$v/m0serve/_bin/m0serve $serve --port $port --metrics --max-keepalive-requests 100" > "$O/$n.out" 2>&1
  rc=$?; [ $rc = 0 ] || bad=$((bad + 1))
  echo "$(date +%T) $v row $i rc=$rc load=$(sysctl -n vm.loadavg) $(grep -E '^  verified ' "$O/$n.out" | tr -s ' ')"
  sleep 2
done
[ "$bad" = 0 ]
