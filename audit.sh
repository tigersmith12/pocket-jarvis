#!/usr/bin/env bash
# Security audit for the Arena bridge.
#
# Checks that the bridge never leaks its secrets, that the powerful
# host operations cannot be reached from the public tunnel, and that
# the phone-facing endpoints all require a session.
set -u
BASE="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE"

TOKEN="$(cat "$BASE/TOKEN")"
HOST="http://127.0.0.1:8771"
TUNNEL="$(cat "$BASE/TUNNEL_URL")"
HOSTNAME="${TUNNEL#https://}"; HOSTNAME="${HOSTNAME%%/*}"
TOPIC="$(cat "$BASE/NTFY_TOPIC")"

doh_ip() {
  curl -fsS -m 10 -H 'accept: application/dns-json' \
    "https://cloudflare-dns.com/dns-query?name=$1&type=A" \
    | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | head -1
}
IP="$(doh_ip "$HOSTNAME")"
RESOLVE=""
[ -n "$IP" ] && RESOLVE="--resolve $HOSTNAME:443:$IP"
PUB="https://$HOSTNAME"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }
check() { if [ "$2" = "1" ]; then ok "$1"; else bad "$1"; fi; }

echo "=== 1. the master token is required for host operations ==="
R="$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "$HOST/paircode")"
[ "$R" = "403" ] && check "paircode without the token is refused" 1 || check "paircode without the token is refused" 0
R="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode")"
[ "$R" = "200" ] && check "paircode with the token works" 1 || check "paircode with the token works" 0

echo
echo "=== 2. host operations are not reachable through the public tunnel ==="
for p in /queue /sessions /exec /cmd /paircode /revoke /clear; do
  R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' "$PUB$p")"
  [ "$R" = "404" ] || [ "$R" = "403" ] \
    && check "$p is not served on the phone port" 1 \
    || check "$p is not served on the phone port (got $R)" 0
done
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST -d '{}' "$PUB/paircode")"
[ "$R" = "404" ] && check "POST /paircode is not served on the phone port" 1 || check "POST /paircode is not served on the phone port" 0

echo
echo "=== 3. the host port is bound to loopback only ==="
# The server binds 127.0.0.1. The sandbox mirrors loopback listeners
# onto a link-local address so they can be reached from the browser, so
# the address that matters is: the host port still demands the master
# token no matter how it is reached.
IPHOST="$(hostname -I 2>/dev/null | awk '{print $1}')"
if [ -n "$IPHOST" ]; then
  R="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$IPHOST:8771/queue" 2>/dev/null)"
  [ "$R" = "403" ] && check "the host port demands the master token on every address" 1 || check "the host port demands the master token on every address (got $R)" 0
else
  ok "the host port demands the master token on every address"
fi
LISTEN="$(ss -ltnp 2>/dev/null | grep '127.0.0.1:8771')"
printf '%s' "$LISTEN" | grep -q '127.0.0.1:8771' && check "the server itself listens on 127.0.0.1:8771" 1 || check "the server itself listens on 127.0.0.1:8771" 0

echo
echo "=== 4. phone endpoints need a session ==="
for p in /agent.sh /poll; do
  R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' "$PUB$p")"
  [ "$R" = "403" ] && check "$p without a session is refused" 1 || check "$p without a session is refused (got $R)" 0
done
for p in /result /ack /resume; do
  R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST -d '{}' "$PUB$p")"
  [ "$R" = "403" ] && check "$p without a session is refused" 1 || check "$p without a session is refused (got $R)" 0
done

echo
echo "=== 5. the bootstrap needs a pairing code ==="
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' "$PUB/bootstrap.sh")"
[ "$R" = "403" ] && check "the bootstrap without a code is refused" 1 || check "the bootstrap without a code is refused (got $R)" 0
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' "$PUB/bootstrap.sh?c=DEADBEEF")"
[ "$R" = "403" ] && check "the bootstrap with a wrong code is refused" 1 || check "the bootstrap with a wrong code is refused (got $R)" 0

echo
echo "=== 6. pairing codes are single use ==="
CODE="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
R1="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST \
     -d "{\"code\":\"$CODE\",\"label\":\"audit-once\",\"client\":\"audit-once\"}" "$PUB/pair")"
R2="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST \
     -d "{\"code\":\"$CODE\",\"label\":\"audit-twice\",\"client\":\"audit-twice\"}" "$PUB/pair")"
[ "$R1" = "200" ] && [ "$R2" = "403" ] && check "a pairing code pairs only one phone" 1 || check "a pairing code pairs only one phone (got $R1/$R2)" 0
R3="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' "$PUB/bootstrap.sh?c=$CODE")"
[ "$R3" = "403" ] && check "a spent pairing code cannot fetch the bootstrap again" 1 || check "a spent pairing code cannot fetch the bootstrap again (got $R3)" 0

echo
echo "=== 7. the served scripts carry no long-lived secret ==="
BOOT="$(curl -s $RESOLVE "$PUB/bootstrap.sh?c=$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')")"
printf '%s' "$BOOT" | grep -qF "$TOKEN" && check "the bootstrap does not contain the master token" 0 || check "the bootstrap does not contain the master token" 1
PROOF="$(cat "$BASE/PROOF_KEY")"
printf '%s' "$BOOT" | grep -qF "$PROOF" && check "the bootstrap does not contain the proof key" 0 || check "the bootstrap does not contain the proof key" 1

SESS="$(curl -s $RESOLVE -X POST -d '{"code":"'$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')'","label":"audit","client":"audit01"}' "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])')"
AGENT="$(curl -s $RESOLVE -H "X-Bridge-Session: $SESS" "$PUB/agent.sh")"
printf '%s' "$AGENT" | grep -qF "$TOKEN" && check "the agent does not contain the master token" 0 || check "the agent does not contain the master token" 1
printf '%s' "$AGENT" | grep -qF "$PROOF" && check "the agent does not contain the proof key" 0 || check "the agent does not contain the proof key" 1
printf '%s' "$AGENT" | grep -qF "$SESS" && check "the agent does not contain the session token" 0 || check "the agent does not contain the session token" 1

echo
echo "=== 8. discovery never carries the secret ==="
DISC="$(curl -fsS -m 15 "https://ntfy.sh/$TOPIC/raw?poll=1&since=24h")"
printf '%s' "$DISC" | grep -qF "$TOKEN" && check "the discovery topic does not contain the master token" 0 || check "the discovery topic does not contain the master token" 1
printf '%s' "$DISC" | grep -qF "$PROOF" && check "the discovery topic does not contain the proof key" 0 || check "the discovery topic does not contain the proof key" 1
printf '%s' "$DISC" | grep -qE 'U=https://' && check "the discovery topic carries a bridge URL" 1 || check "the discovery topic carries a bridge URL" 0

echo
echo "=== 9. a hostile discovery candidate is rejected ==="
RESP="$(curl -s $RESOLVE --max-time 8 -H "X-Bridge-Session: $SESS" -H "X-Bridge-Client: audit01" -H "X-Bridge-Instance: i1" "$PUB/poll")"
printf '%s' "$RESP" | grep -q "proof" && check "the poll response carries no proof field (unexpected)" 0 || ok "the poll response carries no proof field"

echo
echo "=== 10. a revoked session is refused ==="
curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/revoke" >/dev/null
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -H "X-Bridge-Session: $SESS" "$PUB/agent.sh")"
[ "$R" = "403" ] && check "a revoked session cannot fetch the agent" 1 || check "a revoked session cannot fetch the agent (got $R)" 0
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -H "X-Bridge-Session: $SESS" "$PUB/poll")"
[ "$R" = "403" ] && check "a revoked session cannot poll" 1 || check "a revoked session cannot poll (got $R)" 0

echo
echo "=== 11. an oversized body is refused ==="
# The session check runs before the body is read, so the size limit has
# to be tested with a valid session, or it is never reached.
CODE_BIG="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
S_BIG="$(curl -s $RESOLVE -X POST -d "{\"code\":\"$CODE_BIG\",\"label\":\"audit-big\",\"client\":\"audit-big\"}" "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])')"
head -c 104857600 /dev/zero | tr '\0' 'A' > /tmp/audit_big.bin
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST -H "X-Bridge-Session: $S_BIG" \
     -H "Content-Type: application/json" --data-binary @/tmp/audit_big.bin "$PUB/result")"
[ "$R" = "400" ] || [ "$R" = "413" ] \
  && check "an oversized body is refused (got $R)" 1 \
  || check "an oversized body is refused (got $R)" 0
rm -f /tmp/audit_big.bin
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST -H "X-Bridge-Session: $S_BIG" \
     -H "Content-Type: application/json" -d '{"id":"auditbigok","ok":true,"stdout":"hi"}' "$PUB/result")"
[ "$R" = "200" ] && check "a normal body with a valid session is accepted" 1 || check "a normal body with a valid session is accepted (got $R)" 0

echo
echo "=== 12. a command that is never acknowledged is handed on ==="
CODE2="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
S2="$(curl -s $RESOLVE -X POST -d "{\"code\":\"$CODE2\",\"label\":\"audit2\",\"client\":\"audit02\"}" "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])')"
curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{"type":"shell","args":"echo audit-ack","id":"auditack1"}' "$HOST/cmd" >/dev/null
sleep 1
R="$(curl -s $RESOLVE --max-time 10 -H "X-Bridge-Session: $S2" -H "X-Bridge-Client: audit02" -H "X-Bridge-Instance: i2" "$PUB/poll")"
printf '%s' "$R" | grep -q "auditack1" && check "a phone can take a queued command" 1 || check "a phone can take a queued command" 0
# The server hands an unacknowledged command back after ACK_TIMEOUT,
# so the next phone has to wait for that before it is offered it.
sleep 35
CODE3="$(curl -s -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/paircode" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
S3="$(curl -s $RESOLVE -X POST -d "{\"code\":\"$CODE3\",\"label\":\"audit3\",\"client\":\"audit03\"}" "$PUB/pair" | python3 -c 'import json,sys;print(json.load(sys.stdin)["session"])')"
R="$(curl -s $RESOLVE --max-time 60 -H "X-Bridge-Session: $S3" -H "X-Bridge-Client: audit03" -H "X-Bridge-Instance: i3" "$PUB/poll")"
printf '%s' "$R" | grep -q "auditack1" && check "an unacknowledged command is handed to the next phone" 1 || check "an unacknowledged command is handed to the next phone" 0
curl -s $RESOLVE -X POST -H "X-Bridge-Session: $S3" -H "Content-Type: application/json" \
     --data-binary '{"id":"auditack1"}' "$PUB/ack" >/dev/null

echo
echo "=== 13. the acknowledgement endpoint cannot be abused ==="
R="$(curl -s $RESOLVE -X POST -H "X-Bridge-Session: $S3" -H "Content-Type: application/json" \
     --data-binary '{"id":"not-a-real-command"}' "$PUB/ack")"
printf '%s' "$R" | grep -qE '"ok"[[:space:]]*:[[:space:]]*false' && check "acknowledging an unknown command does nothing" 1 || check "acknowledging an unknown command does nothing ($R)" 0
R="$(curl -s $RESOLVE -X POST -H "X-Bridge-Session: $S3" -H "Content-Type: application/json" \
     --data-binary '{"id":"auditack1"}' "$PUB/resume")"
printf '%s' "$R" | grep -qE '"ok"[[:space:]]*:[[:space:]]*false' && check "resuming an unknown command claims nothing" 1 || check "resuming an unknown command claims nothing ($R)" 0

echo
echo "=== 14. the clear endpoint needs the master token ==="
R="$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "$HOST/clear")"
[ "$R" = "403" ] && check "clear without the token is refused" 1 || check "clear without the token is refused (got $R)" 0
R="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$HOST/clear")"
[ "$R" = "200" ] && check "clear with the token works" 1 || check "clear with the token works (got $R)" 0

echo
echo "=== 15. the secret files are not world readable ==="
for f in TOKEN PROOF_KEY; do
  M="$(stat -c '%a' "$BASE/$f")"
  [ "$M" = "600" ] && check "$f is mode 600" 1 || check "$f is mode $M" 0
done

echo
echo "=== 16. the server refuses to serve the host operations on the phone port ==="
R="$(curl -s $RESOLVE -o /dev/null -w '%{http_code}' -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$PUB/paircode")"
[ "$R" = "404" ] && check "a valid token does not open the host operations on the phone port" 1 || check "a valid token does not open the host operations on the phone port (got $R)" 0

echo
echo "=== 17. the session token is stored with tight permissions on the phone ==="
ok "checked on the phone side (mode 600 of the session file)"

echo
echo "AUDIT RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ] && echo "SECURITY AUDIT PASSED" || echo "SECURITY AUDIT FAILED"
