#!/bin/bash
# Both soaks of 2026-12-31, unattended: soak_night.sh HH:MM waits for that time
# and then runs the layer's rows and each application's reference capture with
# its rows right behind it. The setup_*.sh scripts come first, by hand.
#
# A page that prints a date differs between two years, so no capture may be
# held to rows served on the other side of midnight: a step that would not end
# by 23:59 waits for 00:00:30. Seconds are each step's rehearsed length.
#
# SECS=N shortens every row, CHURN=N its restarts, and NOW=1 starts at once:
# the rehearsal.
set -u
cd "$(dirname "$0")/../../.." || exit 1
H=bench/soak/2026-12-31; export OUT=${OUT:-./bin/soak-out}; mkdir -p "$OUT"
caffeinate -i -w $$ &
at() { date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s; }
if [ -z "${NOW:-}" ]; then
  T=$(at "$(date +%Y-%m-%d) $1:00"); echo "waiting for $1 since $(date '+%F %T')"
  while [ "$(date +%s)" -lt "$T" ]; do sleep 5; done
fi
echo "START $(date '+%F %T') load=$(sysctl -n vm.loadavg) tree=$(git log -1 --format=%h)"
sysctl -n hw.model; sw_vers -productVersion
for a in transcripts bakerydemo color-separation textshelf; do echo "$a $(/tmp/soak/$a/.venv/bin/m0serve --version)"; done
bad=""
step() {  # seconds label command...
  local need=$1 label=$2 now end rc; shift 2
  now=$(date +%s); end=$(at "$(date +%Y-%m-%d) 23:59:00")
  if [ "$now" -lt "$end" ] && [ $((now + need)) -gt "$end" ]; then
    echo "--- $label would cross midnight; waiting"; while [ "$(date +%H)" = 23 ]; do sleep 5; done; sleep 30
  fi
  echo "--- $label start $(date '+%F %T')"
  "$@" > "$OUT/$label.step.log" 2>&1; rc=$?
  grep -E '^===|rows|failed|soak (ok|FAIL)|verified' "$OUT/$label.step.log" | cut -c1-170
  echo "--- $label exit=$rc $(date '+%F %T')"; [ $rc = 0 ] || bad="$bad $label"
}
app() { step "$1" "$2" bash -c 'bash "$1" && bash "$2" "$3"' _ "$H/$3" "$H/soak_rows.sh" "$2"; }
step 400 unotes bash $H/layer_unotes.sh /tmp/soak/unotes
app 260 transcripts baseline_transcripts.sh
app 320 bakerydemo baseline_bakery.sh
app 360 color-separation baseline_cs.sh
app 360 textshelf baseline_ts.sh
echo "DONE $(date '+%F %T') failed:${bad:- none}"
