#!/usr/bin/env bash
# Verify ACK-based command delivery.
#
# A command is only removed from the queue once the phone confirms it
# received it. Before this change a command written into a socket whose
# peer was already gone was lost forever.
set -u
BASE="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE"

TOKEN="$(cat "$BASE/TOKEN")"
HOST="http://127.0.0.1:8771"

# Resolve the tunnel host through Cloudflare DoH, because the sandbox
# resolver is unreliable for freshly created Cloudflare hostnames.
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

pair() {
  local code
  code="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" \
         | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
  curl -s $RESOLVE -X POST -d "{\"code\":\"$code\",\"label\":\"$1\",\"client\":\"$2\"}" \
    "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])'
}

# Start from an empty queue. A command left over from an earlier run
# would be handed out instead of the one this run creates, and the
# comparison below would then be meaningless.
clear_queue() {
  # Revoking first wakes any poll that is still parked from an earlier
  # run. A parked poll would otherwise grab the command this run
  # creates and the comparison below would be meaningless.
  curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" \
       -H "Content-Type: application/json" -d '{}' "$HOST/revoke" >/dev/null
  curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" \
       -H "Content-Type: application/json" -d '{}' "$HOST/clear" >/dev/null
  sleep 2
}

echo "=== TEST 1: a command that is never acknowledged must be re-queued ==="
clear_queue
S1="$(pair acktest-a acktest01)"
curl -s -X POST -H "X-Bridge-Token: $TOKEN" \
     -d '{"type":"shell","args":"echo never-acked"}' "$HOST/cmd" >/dev/null
sleep 0.5
R1="$(curl -s $RESOLVE --max-time 10 -H "X-Bridge-Session: $S1" \
      -H "X-Bridge-Client: acktest01" -H "X-Bridge-Instance: i1" "$PUB/poll")"
CID="$(printf '%s' "$R1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')"
echo "  phone A received id=$CID (deliberately not acking)"
S2="$(pair acktest-b acktest02)"
# The server hands an unacknowledged command back after ACK_TIMEOUT, so
# phone B has to wait for that before it is offered the command.
R2="$(curl -s $RESOLVE --max-time 60 -H "X-Bridge-Session: $S2" \
      -H "X-Bridge-Client: acktest02" -H "X-Bridge-Instance: i2" "$PUB/poll")"
CID2="$(printf '%s' "$R2" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("id") or "")')"
if [ -z "$CID" ]; then
  echo "  FAIL: phone A received no command (another phone took it)"
  RESULT1=FAIL
elif [ -z "$CID2" ]; then
  echo "  FAIL: phone B received no command"
  RESULT1=FAIL
elif [ "$CID2" = "$CID" ]; then
  echo "  PASS: the unacknowledged command was handed to phone B"
  RESULT1=PASS
  # Acknowledge it so the command is not handed out a third time.
  curl -s $RESOLVE -X POST -H "X-Bridge-Session: $S2" \
       -H "Content-Type: application/json" --data-binary "{\"id\":\"$CID2\"}" \
       "$PUB/ack" >/dev/null
else
  echo "  FAIL: phone B got '$CID2', expected '$CID'"
  RESULT1=FAIL
fi

echo
echo "=== TEST 2: an acknowledged command is committed and not re-issued ==="
clear_queue
S3="$(pair acktest-c acktest03)"
curl -s -X POST -H "X-Bridge-Token: $TOKEN" \
     -d '{"type":"shell","args":"echo acked-once"}' "$HOST/cmd" >/dev/null
sleep 0.5
R3="$(curl -s $RESOLVE --max-time 10 -H "X-Bridge-Session: $S3" \
      -H "X-Bridge-Client: acktest03" -H "X-Bridge-Instance: i3" "$PUB/poll")"
CID3="$(printf '%s' "$R3" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])')"
curl -s $RESOLVE -X POST -H "X-Bridge-Session: $S3" \
     -H "Content-Type: application/json" --data-binary "{\"id\":\"$CID3\"}" \
     "$PUB/ack" >/dev/null
echo "  phone C received id=$CID3 and acknowledged it"
sleep 40
S4="$(pair acktest-d acktest04)"
R4="$(curl -s $RESOLVE --max-time 45 -H "X-Bridge-Session: $S4" \
      -H "X-Bridge-Client: acktest04" -H "X-Bridge-Instance: i4" "$PUB/poll")"
CID4="$(printf '%s' "$R4" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("id") or "")')"
if [ -z "$CID3" ]; then
  echo "  FAIL: phone C received no command"
  RESULT2=FAIL
elif [ -z "$CID4" ]; then
  echo "  PASS: the acknowledged command was not handed to anybody else"
  RESULT2=PASS
else
  echo "  FAIL: phone D received id=$CID4"
  RESULT2=FAIL
fi

echo
echo "=== TEST 3: the revoked list tells a restarting phone what was taken back ==="
clear_queue
REVOKED="$(printf '%s' "$R2" | python3 -c 'import json,sys;print(" ".join(json.load(sys.stdin).get("revoked") or []))')"
if [ "$REVOKED" != "" ]; then
  echo "  PASS: revoked list contains '$REVOKED'"
  RESULT3=PASS
else
  echo "  FAIL: revoked list is empty"
  RESULT3=FAIL
fi

echo
echo "TEST 1: $RESULT1   TEST 2: $RESULT2   TEST 3: $RESULT3"
[ "$RESULT1$RESULT2$RESULT3" = "PASSPASSPASS" ] && echo "ALL ACK TESTS PASSED" || echo "SOME ACK TESTS FAILED"
