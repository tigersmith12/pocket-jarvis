#!/usr/bin/env bash
# Runs the REAL agent.sh on this machine against a fake adb, using the
# real bridge server over the real public tunnel. This exercises exactly
# the code path the phone will run: pairing code -> session token ->
# agent download -> long poll.
#
# Like a real phone, the session token is KEPT between restarts. The
# agent reuses it instead of pairing again, so restarting the agent does
# not invalidate the old session.
set -u
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export HOME="${FAKE_HOME:-/tmp/fakephone}"
mkdir -p "$HOME"

# Put the fake adb first on PATH. Copy (not symlink) so edits take effect.
mkdir -p "$HOME/bin"
cp "$BASE/fake_adb.sh" "$HOME/bin/adb"
chmod +x "$HOME/bin/adb"
export PATH="$HOME/bin:$PATH"
export FAKE_ADB_LOG="$HOME/fake-adb.log"

MASTER="$(cat "$BASE/TOKEN")"
LOCAL="http://127.0.0.1:${BRIDGE_HOST_PORT:-8771}"
URL="$(cat "$BASE/TUNNEL_URL")"

# A stable client id for this fake phone.
CLIENT_FILE="$HOME/.bridge-client"
CLIENT="$(cat "$CLIENT_FILE" 2>/dev/null)"
if [ -z "$CLIENT" ]; then
  CLIENT="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s' "$CLIENT" > "$CLIENT_FILE"
fi

# Reuse the stored session if it is still good. Only pair when there is
# no session or the bridge rejects it.
SESSION_FILE="$HOME/.bridge-session"
SESSION="$(cat "$SESSION_FILE" 2>/dev/null)"
if [ -n "$SESSION" ]; then
  code="$(curl -s --max-time 30 -o /dev/null -w '%{http_code}' \
          -H "X-Bridge-Session: $SESSION" "$URL/health" 2>/dev/null)"
  # /health is public, so probe with a real phone endpoint instead.
  code="$(curl -s --max-time 30 -o /dev/null -w '%{http_code}' \
          -H "X-Bridge-Session: $SESSION" "$URL/agent.sh" 2>/dev/null)"
  if [ "$code" = "200" ]; then
    echo "reusing existing session (${SESSION: -8})"
  else
    echo "stored session rejected, pairing again"
    SESSION=""
  fi
fi

if [ -z "$SESSION" ]; then
  CODE="$(curl -s --max-time 20 -X POST -H "X-Bridge-Token: $MASTER" \
          -H "Content-Type: application/json" -d '{}' "$LOCAL/paircode" \
          | python3 -c 'import json,sys;print(json.load(sys.stdin).get("code",""))')"
  if [ -z "$CODE" ]; then
    echo "could not mint a pairing code" >&2
    exit 1
  fi
  echo "pairing code: $CODE"

  # The phone fetches the bootstrap over the PUBLIC tunnel using the code.
  curl -fsS --max-time 40 "$URL/bootstrap.sh?c=$CODE" -o "$HOME/setup.sh" \
    || { echo "bootstrap download failed" >&2; exit 1; }
  echo "bootstrap downloaded from $URL"

  # The pairing endpoint returns a session token; store it like the phone does.
  SESSION="$(curl -fsS --max-time 40 -X POST -H "Content-Type: application/json" \
              --data-binary "{\"code\":\"$CODE\",\"label\":\"fake-phone\",\"client\":\"$CLIENT\"}" \
              "$URL/pair" \
              | python3 -c 'import json,sys;print(json.load(sys.stdin).get("session",""))')"
  if [ -z "$SESSION" ]; then
    echo "pairing failed" >&2
    exit 1
  fi
  umask 077
  printf '%s' "$SESSION" > "$SESSION_FILE"
  chmod 600 "$SESSION_FILE"
  echo "session stored: $SESSION_FILE"
fi

# Fetch the agent exactly the way the phone does, with the session token.
curl -fsS --max-time 40 -H "X-Bridge-Session: $SESSION" "$URL/agent.sh" -o "$HOME/agent.sh"
chmod +x "$HOME/agent.sh"
echo "agent downloaded from $URL"
grep -E '^(BRIDGE|TOPIC|PROOF)=' "$HOME/agent.sh" | sed 's/\(PROOF=\).*/\1<hmac>/'

exec bash "$HOME/agent.sh"
