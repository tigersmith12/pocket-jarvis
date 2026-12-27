#!/usr/bin/env bash
# Run many commands one after another and check that every one lands.
set -u
BASE="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE"

N="${1:-20}"
PASS=0; FAIL=0
for i in $(seq 1 "$N"); do
  R="$(timeout 90 "$BASE/bridge.sh" shell "echo seq-$i" 2>&1)"
  if printf '%s' "$R" | grep -q "seq-$i"; then
    PASS=$((PASS+1))
  else
    FAIL=$((FAIL+1)); echo "  FAIL seq-$i -> $R"
  fi
done
echo "sequential: PASS=$PASS FAIL=$FAIL"
[ "$PASS" = "$N" ] && echo "SEQUENTIAL OK" || echo "SEQUENTIAL FAILED"
