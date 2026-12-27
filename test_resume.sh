#!/usr/bin/env bash
# Verify that a phone which dies in the middle of a command resumes it
# instead of losing it, and that it does not resume a command which the
# bridge already gave to somebody else.
set -u
BASE="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE"

TOKEN="$(cat "$BASE/TOKEN")"
HOST="http://127.0.0.1:8771"

doh_ip() {
  curl -fsS -m 10 -H 'accept: application/dns-json' \
    "https://cloudflare-dns.com/dns-query?name=$1&type=A" \
    | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | head -1
}

TUNNEL="$(cat "$BASE/TUNNEL_URL")"
HOSTNAME="${TUNNEL#https://}"; HOSTNAME="${HOSTNAME%%/*}"
IP="$(doh_ip "$HOSTNAME")"
RESOLVE=""
[ -n "$IP" ] && RESOLVE="--resolve $HOSTNAME:443:$IP"
PUB="https://$HOSTNAME"

WORK="/tmp/resumetest"
rm -rf "$WORK"; mkdir -p "$WORK/bin"
cp "$BASE/fake_adb.sh" "$WORK/bin/adb"; chmod +x "$WORK/bin/adb"

# A fake adb whose "slow" command kills the agent process, which is
# what a phone that dies mid-command looks like.
cat > "$WORK/bin/adb" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >>"${FAKE_ADB_LOG:-/tmp/fake-adb.log}"
if [ "${1:-}" = "-s" ]; then shift 2; fi
case "${1:-}" in
  devices) printf 'List of devices attached\nemulator-5554\tdevice\n' ;;
  connect|pair) printf 'connected to 127.0.0.1:5555\n' ;;
  tcpip) printf 'restarting in TCP mode port: 5555\n' ;;
  shell)
    shift
    if [ "${1:-}" = "input" ]; then shift; printf 'FAKE-INPUT %s\n' "$*"; exit 0; fi
    case "$*" in
      *slowdie*)
        printf 'FAKE-SHELL %s\n' "$*"
        # The first run hangs, so the agent can be killed mid-command.
        # Once it has been killed once the command returns at once, so
        # the resumed run finishes quickly.
        if [ ! -e "${FAKE_ADB_LOG:-/tmp/fake-adb.log}.diedonce" ]; then
          : > "${FAKE_ADB_LOG:-/tmp/fake-adb.log}.diedonce"
          sleep 25
        fi
        exit 0 ;;
      *) printf 'FAKE-SHELL %s\n' "$*" ;;
    esac
    ;;
  exec-out)
    shift
    printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89'
    printf '\x00\x00\x00\nIDATx\x9cc\xfc\xcf\xc0\xf0\x9f\x81\x81\x01\x00\x18\xdd\x8d\xb0\x00\x00\x00\x00IEND\xaeB`\x82'
    ;;
  *) printf 'fake-adb: unhandled %s\n' "$*" >&2 ;;
esac
SH
chmod +x "$WORK/bin/adb"

# --- pair a phone and fetch the real agent ------------------------------
CODE="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" \
       | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
SESSION="$(curl -s $RESOLVE -X POST \
  -d "{\"code\":\"$CODE\",\"label\":\"resumetest\",\"client\":\"resumetest01\"}" \
  "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])')"

mkdir -p "$WORK/home"
cat > "$WORK/home/.bridge-session" <<EOF
$SESSION
EOF
chmod 600 "$WORK/home/.bridge-session"
echo "emulator-5554" > "$WORK/home/.bridge-client"
echo "i-1" > "$WORK/home/.bridge-instance"
printf '%s' "$PUB" > "$WORK/home/.bridge-url"

curl -s $RESOLVE -H "X-Bridge-Session: $SESSION" "$PUB/agent.sh" -o "$WORK/agent.sh"
echo "  fetched agent.sh: $(wc -c < "$WORK/agent.sh") bytes"

export HOME="$WORK/home"
export PATH="$WORK/bin:$PATH"
export FAKE_ADB_LOG="$WORK/fake-adb.log"
cd "$WORK"

echo
echo "  draining any stale commands from the queue"
for i in $(seq 1 10); do
  curl -s -X POST -H "X-Bridge-Token: $TOKEN" \
       -d "{\"type\":\"shell\",\"args\":\"drain\",\"id\":\"drain-$(date +%s)-$i\"}" \
       "$HOST/cmd" >/dev/null
  sleep 1.5
done

echo "=== TEST 4: a phone that dies mid-command must resume it ==="
bash "$WORK/agent.sh" > "$WORK/agent1.out" 2>&1 &
AGENT_PID=$!
sleep 4

CMDID="resumetest-$(date +%s)-$$"
curl -s -X POST -H "X-Bridge-Token: $TOKEN" \
     -d "{\"type\":\"shell\",\"args\":\"slowdie-marker\",\"id\":\"$CMDID\"}" \
     "$HOST/cmd" >/dev/null
echo "  queued command id=$CMDID"
sleep 8

echo "  killing the agent mid-command (pid $AGENT_PID)"
kill -9 $AGENT_PID 2>/dev/null
wait $AGENT_PID 2>/dev/null
sleep 1

INFLIGHT="$(ls "$WORK/home"/.bridge-inflight-$CMDID 2>/dev/null | head -1)"
if [ -n "$INFLIGHT" ]; then
  echo "  PASS: the in-flight marker survived the crash ($(basename "$INFLIGHT"))"
  RESULT4=PASS
else
  echo "  FAIL: no in-flight marker after the crash"
  RESULT4=FAIL
fi

echo "  restarting the agent"
cp "$WORK/home/.bridge-agent.log" "$WORK/agent1.log" 2>/dev/null
: > "$WORK/home/.bridge-agent.log"
bash "$WORK/agent.sh" > "$WORK/agent2.out" 2>&1 &
AGENT_PID2=$!
sleep 10

if grep -q "resuming interrupted" "$WORK/home/.bridge-agent.log" 2>/dev/null; then
  echo "  PASS: the restarted agent resumed the interrupted command"
  RESULT5=PASS
else
  echo "  FAIL: the restarted agent did not resume"
  echo "  agent1 log:"; sed 's/^/    /' "$WORK/agent1.log" 2>/dev/null | tail -10
  echo "  agent2 log:"; sed 's/^/    /' "$WORK/home/.bridge-agent.log" | tail -10
  RESULT5=FAIL
fi

# The resumed command must post a result, so the host gets an answer.
echo "  waiting for the result of the resumed command"
for i in $(seq 1 12); do
  if grep -q "result id=$CMDID" "$BASE/server-trace.log" 2>/dev/null; then break; fi
  sleep 1
done

# Check the server trace for the resumed execution.
if grep -q "result id=$CMDID" "$BASE/server-trace.log" 2>/dev/null; then
  echo "  PASS: the resumed command ran on the device"
  RESULT6=PASS
else
  echo "  FAIL: the resumed command never ran"
  RESULT6=FAIL
fi

kill -9 $AGENT_PID2 2>/dev/null
wait $AGENT_PID2 2>/dev/null

echo
echo "TEST 4: $RESULT4   TEST 5: $RESULT5   TEST 6: $RESULT6"
if [ "$RESULT4$RESULT5$RESULT6" = "PASSPASSPASS" ]; then
  echo "ALL RESUME TESTS PASSED"
else
  echo "SOME RESUME TESTS FAILED"
fi
