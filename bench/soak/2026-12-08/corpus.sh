#!/bin/bash
# The 1.19.0 re-soak's corpus: each checkout's venv and data, then each
# reference capture, one after another. One log line per step's end.
cd "$(dirname "$0")" || exit 1
D=$PWD
step() {
  echo "=== $1 start $(date +%H:%M:%S)"
  bash "$D/$1" > "/tmp/soak/$1.log" 2>&1
  echo "=== $1 exit=$? $(date +%H:%M:%S)"; tail -6 "/tmp/soak/$1.log" | cut -c1-200
}
step setup_transcripts.sh
step setup_bakerydemo.sh
step setup_cs.sh
step setup_textshelf.sh
step baseline_transcripts.sh
step baseline_bakery.sh
step baseline_cs.sh
step baseline_ts.sh
echo "=== corpus done $(date +%H:%M:%S)"
