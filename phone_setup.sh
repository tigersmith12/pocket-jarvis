#!/data/data/com.termux/files/usr/bin/bash
# ---------------------------------------------------------------------------
# Arena phone bridge setup.
#
# This script carries no credential. It installs the tools, pairs adb to
# this phone, asks the human for the one-time pairing code, exchanges it
# for a session token, and stores that token on the phone.
#
# The session token lives in ~/.bridge-session (mode 0600) and is never
# published anywhere. The discovery topic carries only the bridge URL, so
# a tunnel restart on the host heals itself without re-pairing.
# ---------------------------------------------------------------------------
set -u

BRIDGE="__BRIDGE_URL__"
TOPIC="__DISCOVERY_TOPIC__"
AGENT_PATH="$HOME/.arena-bridge-agent.sh"
SESSION_FILE="$HOME/.bridge-session"

# Resolve the live bridge address from the discovery topic.
#
# The URL baked in above is only a starting guess: the Cloudflare tunnel
# hostname changes whenever the tunnel restarts. The topic is the one
# address that never changes, so we ask it where the bridge is right now.
#
# Several candidates are tried, newest first. The newest entry is not
# always reachable: DNS for a brand new hostname takes a moment to
# propagate, and the phone may briefly have a stale resolver answer.
resolve_bridge() {
  local candidates code u attempt
  for attempt in 1 2 3 4 5 6; do
    candidates="$(doh_get "https://ntfy.sh/${TOPIC}/raw?poll=1&since=24h" 2>/dev/null \
                  | grep -oE 'U=https://[^ ]+' | tail -6 | tac)"
    if [ -z "$candidates" ]; then
      sleep 5
      continue
    fi
    for u in $candidates; do
      u="${u#U=}"
      code="$(curl -s --max-time 15 -o /dev/null -w '%{http_code}' "$u/health" 2>/dev/null)"
      if [ "$code" != "200" ]; then
        # A brand new tunnel hostname can be missing from the local
        # resolver cache, so fall back to DNS-over-HTTPS.
        host="${u#https://}"; host="${host%%/*}"
        ip="$(doh_resolve "$host")"
        if [ -n "$ip" ]; then
          code="$(curl -s --max-time 15 -o /dev/null -w '%{http_code}' \
                  --resolve "${host}:443:${ip}" "$u/health" 2>/dev/null)"
        fi
      fi
      if [ "$code" = "200" ]; then
        BRIDGE="$u"
        return 0
      fi
    done
    sleep 5
  done
  return 1
}

# A stable label for this phone, so the host can tell phones apart.
CLIENT_FILE="$HOME/.bridge-client"
CLIENT_LABEL="$(cat "$CLIENT_FILE" 2>/dev/null)"
if [ -z "$CLIENT_LABEL" ]; then
  CLIENT_LABEL="$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s' "$CLIENT_LABEL" > "$CLIENT_FILE"
  chmod 600 "$CLIENT_FILE"
fi

say()  { printf '\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m%s\033[0m\n' "$*"; exit 1; }

__DOH_HELPERS__

say "=== Arena phone bridge setup ==="

# Find the live bridge address before doing anything else.
say "[0/5] locating the bridge..."
if resolve_bridge; then
  say "      bridge: $BRIDGE"
else
  warn "      could not reach the bridge yet; using $BRIDGE"
fi

# ---- 1. packages ----------------------------------------------------------
say "[1/5] installing packages..."
pkg update -y >/dev/null 2>&1
pkg install -y android-tools curl coreutils python >/dev/null 2>&1
command -v adb     >/dev/null 2>&1 || die "adb install failed. Run: pkg install android-tools"
command -v curl    >/dev/null 2>&1 || die "curl install failed. Run: pkg install curl"
command -v base64  >/dev/null 2>&1 || die "coreutils missing. Run: pkg install coreutils"

# Termux may provide the interpreter as python or python3.
PY=""
if command -v python3 >/dev/null 2>&1; then PY=python3
elif command -v python >/dev/null 2>&1; then PY=python
fi
[ -n "$PY" ] || die "python missing. Run: pkg install python"

say "      adb    -> $(command -v adb)"
say "      curl   -> $(command -v curl)"
say "      $PY -> $(command -v "$PY")"

# ---- 2. adb pairing -------------------------------------------------------
have_device() { adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {f=1} END{exit !f}'; }
dev_serial()  { adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}' | head -1; }

say "[2/5] checking adb..."
if ! have_device; then
  adb connect 127.0.0.1:5555 >/dev/null 2>&1
  sleep 1
fi

if ! have_device; then
  warn ""
  warn "One-time pairing needed. On the phone:"
  warn "  a. Settings > About phone > Software information > tap Build number 7 times"
  warn "  b. Settings > Developer options > Wireless debugging > ON"
  warn "  c. Tap 'Pair device with pairing code' and leave that dialog open"
  warn ""
  read -r -p "  Pairing port from the dialog: " PAIRPORT
  [ -z "$PAIRPORT" ] && die "no port entered"
  say "      adb pair 127.0.0.1:$PAIRPORT"
  adb pair "127.0.0.1:$PAIRPORT" || die "pairing failed -- the code changes each time, reopen the dialog and retry"
  say ""
  warn "  Now reopen Developer options > Wireless debugging and read 'IP address & Port'"
  read -r -p "  Connection port: " CONNPORT
  [ -z "$CONNPORT" ] && die "no port entered"
  adb connect "127.0.0.1:$CONNPORT" || die "connect failed"
  sleep 1
fi

have_device || die "still no adb device"
say "      device: $(dev_serial)"

# Pin the port so it keeps working when wireless debugging is toggled off.
adb -s "$(dev_serial)" tcpip 5555 >/dev/null 2>&1
sleep 1
adb connect 127.0.0.1:5555 >/dev/null 2>&1
say "      pinned:  $(dev_serial)"

# ---- 3. pairing code ------------------------------------------------------
say "[3/5] pairing with the bridge..."
# The code comes from the command that launched this script when there is
# one, so the whole setup can run unattended. Otherwise ask for it.
PAIRCODE="${BRIDGE_PAIR_CODE:-${1:-__PAIR_CODE__}}"
if [ -z "$PAIRCODE" ]; then
  warn ""
  warn "  On the host, run:  ./bridge.sh pair"
  warn "  It prints a one-time code. Enter it here."
  warn ""
  read -r -p "  Pairing code: " PAIRCODE
fi
PAIRCODE="$(printf '%s' "$PAIRCODE" | tr 'a-z' 'A-Z' | tr -d ' ')"
[ -z "$PAIRCODE" ] && die "no pairing code entered"

# ---- 4. exchange the code for a session token ------------------------------
say "[4/5] exchanging the code for a session token..."
# The status code is checked separately so a rejected code is not
# reported as "cannot reach the bridge". They are different problems
# and need different fixes.
pair_body="$HOME/.bridge-pair-body"
pair_code="$(curl -s --max-time 60 -o "$pair_body" -w '%{http_code}' -X POST \
        $(doh_resolve_args "$BRIDGE") \
        -H "Content-Type: application/json" \
        --data-binary "{\"code\":\"$PAIRCODE\",\"label\":\"$CLIENT_LABEL\",\"client\":\"$CLIENT_LABEL\"}" \
        "$BRIDGE/pair" 2>/dev/null)"

case "$pair_code" in
  200) ;;
  403)
    warn ""
    warn "The bridge rejected the pairing code."
    warn "It is single-use and expires after an hour, so it may have"
    warn "already been used or have expired while the packages installed."
    warn ""
    warn "On the host, run:  ./bridge.sh phone"
    warn "and run the command it prints on the phone again."
    warn ""
    exit 1
    ;;
  000)
    warn ""
    warn "Could not reach the bridge at $BRIDGE"
    warn "Check that the phone has internet access and try again."
    warn ""
    exit 1
    ;;
  *)
    warn ""
    warn "The bridge answered with HTTP $pair_code: $(cat "$pair_body" 2>/dev/null)"
    warn ""
    exit 1
    ;;
esac

resp="$(cat "$pair_body" 2>/dev/null)"
rm -f "$pair_body"

SESSION="$(printf '%s' "$resp" | "$PY" -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
print(d.get("session", ""))
' 2>/dev/null)"

[ -n "$SESSION" ] || die "the bridge did not return a session token"

# Store the session token on the phone with tight permissions. This is the
# only copy of the credential outside the host.
umask 077
printf '%s' "$SESSION" > "$SESSION_FILE"
chmod 600 "$SESSION_FILE"
say "      session stored: $SESSION_FILE (mode 600)"

# ---- 5. fetch the agent and start it ---------------------------------------
say "[5/5] downloading the agent..."
curl -fsS --max-time 60 $(doh_resolve_args "$BRIDGE") \
  -H "X-Bridge-Session: $SESSION" "$BRIDGE/agent.sh" -o "$AGENT_PATH" \
  || die "could not download the agent from $BRIDGE"
[ -s "$AGENT_PATH" ] || die "agent download was empty"
chmod +x "$AGENT_PATH"
say "      saved:  $AGENT_PATH"

say ""
pkill -f arena-bridge-agent 2>/dev/null
# Supervise the agent. If it crashes, it is started again, and on the
# way up it finishes any command it was interrupted in the middle of
# running. A phone that loses the agent would otherwise silently stop
# answering.
#
# The pids are written to files so the agent can be stopped or
# restarted without matching the wrong process.
nohup bash -c '
  echo $$ > "$HOME/.bridge-supervisor.pid"
  while true; do
    bash "$1" >>"$HOME/.bridge-agent.out" 2>&1 &
    child=$!
    echo "$child" > "$HOME/.bridge-agent.pid"
    wait "$child"
    code=$?
    case "$code" in
      3|4)
        echo "[$(date -u +%FT%TZ)] agent stopped (code $code); re-pairing is required" \
          >>"$HOME/.bridge-agent.out"
        exit "$code"
        ;;
    esac
    echo "[$(date -u +%FT%TZ)] agent exited (code $code), restarting in 2s" \
      >>"$HOME/.bridge-agent.out"
    sleep 2
  done
' _ "$AGENT_PATH" >/dev/null 2>&1 &
sleep 6

if pgrep -f arena-bridge-agent >/dev/null; then
  say "=== DONE - the bridge is live ==="
  say "Keep Termux running (termux-wake-lock stops it sleeping)."
  say ""
  say "Ask me: 'take a screenshot of my phone' / 'tap the start button'."
  say ""
  say "Logs: tail -f \$HOME/.bridge-agent.log"
else
  warn "agent did not start. Output:"
  tail -20 "$HOME/.bridge-agent.out" 2>/dev/null
  exit 1
fi
