#!/usr/bin/env bash
# Kill the phone's agent repeatedly and check that every command still
# lands. The agent supervisor restarts the agent, which then finishes
# whatever it was interrupted in the middle of.
set -u
BASE="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE"

PHONE_HOME="${PHONE_HOME:-/tmp/regress}"
PIDFILE="$PHONE_HOME/.bridge-agent.pid"

PASS=0; FAIL=0
for i in $(seq 1 10); do
  # Kill only the agent, never the supervisor that restarts it.
  if [ -f "$PIDFILE" ]; then
    kill -9 "$(cat "$PIDFILE")" 2>/dev/null
  fi
  sleep 0.5
  R="$(timeout 90 "$BASE/bridge.sh" shell "echo churn-$i" 2>&1)"
  if printf '%s' "$R" | grep -q "churn-$i"; then
    PASS=$((PASS+1)); echo "  PASS churn-$i"
  else
    FAIL=$((FAIL+1)); echo "  FAIL churn-$i -> $R"
  fi
done
echo "churn: PASS=$PASS FAIL=$FAIL"
[ "$PASS" = "10" ] && echo "CHURN OK" || echo "CHURN FAILED"
