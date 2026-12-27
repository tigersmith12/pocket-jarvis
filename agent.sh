#!/data/data/com.termux/files/usr/bin/bash
# ---------------------------------------------------------------------------
# Arena phone bridge agent.
#
# Long-polls the bridge server for commands, runs them through `adb shell`
# against this same phone, and posts the results back.
#
# The bridge address is re-read from the discovery topic whenever the
# connection breaks, so a tunnel restart on the other side heals itself.
#
# The discovery topic carries the endpoint URL and nothing else. This agent
# keeps its own session token in ~/.bridge-session and never accepts a
# credential from the network.
# ---------------------------------------------------------------------------
set -u

BRIDGE="__BRIDGE_URL__"
TOPIC="__DISCOVERY_TOPIC__"
PROOF="__BRIDGE_PROOF__"
SERIAL="${BRIDGE_SERIAL:-127.0.0.1:5555}"
LOG="${HOME}/.bridge-agent.log"
CLIENT_FILE="${HOME}/.bridge-client"
SESSION_FILE="${HOME}/.bridge-session"
DONE_FILE="${HOME}/.bridge-done-ids"

# A stable id for this phone, kept across restarts.
CLIENT="$(cat "$CLIENT_FILE" 2>/dev/null)"
if [ -z "$CLIENT" ]; then
  CLIENT="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s' "$CLIENT" > "$CLIENT_FILE"
fi

# An id for THIS agent process. The server keys its poll generations on
# it, so when an agent restarts, the new one supersedes any poll thread
# the old one left parked on a socket that is about to die. Without this,
# a stale waiter can wake up, take a command and write it into a socket
# nobody is reading, and that command is lost.
INSTANCE="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"

# The session token is minted once by the pairing step and kept on the
# phone. It is never read from the network.
SESSION="$(cat "$SESSION_FILE" 2>/dev/null)"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >>"$LOG"; }
say() { printf '%s\n' "$*"; }

__DOH_HELPERS__

# The discovery topic holds one line per publish:
#   U=<bridge-url>
# It carries no credential, so nothing here can leak the session token.
discover() {
  [ -n "$TOPIC" ] || return 1
  local attempt code got new_url raw u candidates
  for attempt in 1 2 3 4 5 6 7 8; do
    # poll=1 is required: without it the raw endpoint streams and never
    # ends. since=24h keeps returning the recent window every time.
    raw="$(doh_get "https://ntfy.sh/${TOPIC}/raw?poll=1&since=24h" 2>/dev/null)"
    # Try the newest candidates first. The newest entry is not always
    # reachable: DNS for a brand new tunnel hostname takes a moment to
    # propagate, so an older, already-cached entry may work better.
    candidates="$(printf '%s' "$raw" | grep -oE 'U=https://[^ ]+' | tail -6 | tac)"
    if [ -z "$candidates" ]; then
      log "discovery: topic had no endpoint (try $attempt)"
      sleep 5
      continue
    fi

    for u in $candidates; do
      new_url="${u#U=}"

      # Only switch once the candidate answers AND proves it is really
      # our bridge. The proof is an HMAC the host alone can compute, so a
      # hostile endpoint published to the topic cannot impersonate it.
      code="$(curl -s --max-time 20 -o "$HOME/.bridge-health" -w '%{http_code}' \
              "$new_url/health" 2>/dev/null)"
      if [ "$code" != "200" ]; then
        # A brand new tunnel hostname can be missing from the local
        # resolver cache, so fall back to DNS-over-HTTPS when the ordinary
        # lookup comes up empty.
        host="${new_url#https://}"; host="${host%%/*}"
        ip="$(doh_resolve "$host")"
        if [ -n "$ip" ]; then
          code="$(curl -s --max-time 20 -o "$HOME/.bridge-health" -w '%{http_code}' \
                  --resolve "${host}:443:${ip}" "$new_url/health" 2>/dev/null)"
        fi
      fi
      if [ "$code" != "200" ]; then
        log "discovery candidate $new_url answered $code"
        continue
      fi
      got="$(grep -oE '"proof"[[:space:]]*:[[:space:]]*"[0-9a-f]+"' "$HOME/.bridge-health" 2>/dev/null \
             | grep -oE '[0-9a-f]{64}' | head -1)"
      if [ -n "$PROOF" ] && [ "$got" != "$PROOF" ]; then
        log "discovery candidate $new_url failed the server proof"
        continue
      fi
      BRIDGE="$new_url"
      printf '%s' "$BRIDGE" > "${HOME}/.bridge-url"
      return 0
    done

    # None of them answered. Re-read the topic next round: a newer
    # endpoint may have been published since this one.
    sleep 5
  done
  return 1
}

pick_device() {
  adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}' | head -1
}
device_ok() { [ -n "$(pick_device)" ]; }

ensure_device() {
  if device_ok; then SERIAL="$(pick_device)"; return 0; fi
  adb connect "127.0.0.1:5555" >/dev/null 2>&1
  sleep 1
  if device_ok; then SERIAL="$(pick_device)"; return 0; fi
  return 1
}

run_command() {
  local type="$1" args="$2"
  case "$type" in
    shell)     adb -s "$SERIAL" shell "$args" 2>&1 ;;
    exec-out)  adb -s "$SERIAL" exec-out "$args" 2>/dev/null | base64 -w0 ;;
    input)     adb -s "$SERIAL" shell input "$args" 2>&1 ;;
    ping)      echo "pong" ;;
    *)         echo "unknown type: $type" ;;
  esac
}

# Send a command's result back to the bridge.
#
# The result is retried, because a result that never arrives leaves the
# host waiting for an answer that will not come, and the command looks
# like it hung even though the phone ran it.
post_result() {
  local id="$1" out="$2" attempt=1
  # The payload goes through a file, not a shell variable passed as a
  # curl argument: a screenshot is ~2.6 MB of base64, and a single
  # command-line argument is capped at 128 KB, so curl would fail to
  # even start ("Argument list too long") and every retry would fail
  # the same way. Small results never hit the cap, which is why only
  # screenshots were lost.
  local tmpfile="${HOME}/.bridge-result.json"

  if ! printf '%s' "$out" | "$PY" -c '
import json, sys
print(json.dumps({"id": sys.argv[1], "ok": True, "stdout": sys.stdin.read(), "stderr": ""}))
' "$id" > "$tmpfile" 2>/dev/null || [ ! -s "$tmpfile" ]; then
    printf '{"id":"%s","ok":false,"stdout":"","stderr":"encode failed"}' "$id" > "$tmpfile"
  fi

  while [ "$attempt" -le 5 ]; do
    if curl -s --max-time 60 -o /dev/null -w '%{http_code}' -X POST \
         $(doh_resolve_args "$BRIDGE") \
         -H "X-Bridge-Session: $SESSION" \
         -H "Content-Type: application/json" \
         --data-binary "@$tmpfile" \
         "$BRIDGE/result" 2>/dev/null | grep -q '^200$'; then
      return 0
    fi
    log "result post failed (attempt $attempt), retrying"
    attempt=$((attempt + 1))
    sleep 2
  done
  log "result for id=$id could not be delivered"
  return 1
}

# Confirm to the bridge that this command has arrived.
#
# Writing a command into a socket is not proof that it arrived: the
# kernel accepts the bytes even when the phone is already gone, and the
# command is then lost forever. Acknowledging the command the moment it
# is received lets the server hand an unacknowledged command back to
# the queue instead of losing it.
#
# The acknowledgement is retried, and it is sent for every command that
# is taken responsibility for. An unacknowledged command is handed back
# to the queue, so failing to acknowledge one makes the server keep
# offering it, which blocks everything behind it.
post_ack() {
  local id="$1" payload attempt=1

  payload="{\"id\":\"$id\"}"

  while [ "$attempt" -le 5 ]; do
    if curl -s --max-time 30 -o /dev/null -w '%{http_code}' -X POST \
         $(doh_resolve_args "$BRIDGE") \
         -H "X-Bridge-Session: $SESSION" \
         -H "Content-Type: application/json" \
         --data-binary "$payload" \
         "$BRIDGE/ack" 2>/dev/null | grep -q '^200$'; then
      return 0
    fi
    log "ack failed (attempt $attempt), retrying"
    attempt=$((attempt + 1))
    sleep 2
  done
  log "ack for id=$id could not be delivered"
  return 1
}

# Parse the poll response with Python so that quoted args, backslashes and
# newlines in the command survive intact.
parse_poll() {
  "$PY" - "$1" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if not d.get("id"):
    sys.exit(2)
print(d["id"])
print(d.get("type", "shell"))
print(d.get("args", ""))
PY
}

# Print the ids the server has taken back from a phone that never
# acknowledged them.
parse_revoked() {
  "$PY" - "$1" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
for i in d.get("revoked") or []:
    print(i)
PY
}

# Ask the bridge whether this phone still owns a command it was
# interrupted in the middle of running.
post_resume() {
  local id="$1" payload
  payload="{\"id\":\"$id\"}"
  curl -s --max-time 20 -X POST \
    $(doh_resolve_args "$BRIDGE") \
    -H "X-Bridge-Session: $SESSION" \
    -H "Content-Type: application/json" \
    --data-binary "$payload" \
    "$BRIDGE/resume" 2>/dev/null
}

# Run one command and report it. Shared by the normal poll loop and by
# the recovery path that re-runs commands interrupted by a crash.
execute_command() {
  local id="$1" ctype="$2" cargs="$3" out

  out="$(run_command "$ctype" "$cargs")"

  # Record the result before posting it, so a crash in between still
  # leaves the command marked as done.
  printf '%s' "$out" > "$HOME/.bridge-done-$id" 2>/dev/null
  printf '%s\n' "$id" >> "$DONE_FILE"
  rm -f "$HOME/.bridge-inflight-$id" 2>/dev/null

  post_result "$id" "$out"
  log "done id=$id bytes=${#out}"
}

main() {
  command -v adb    >/dev/null 2>&1 || { say "adb missing:     pkg install android-tools"; exit 1; }
  command -v curl   >/dev/null 2>&1 || { say "curl missing:    pkg install curl"; exit 1; }
  command -v base64 >/dev/null 2>&1 || { say "base64 missing:  pkg install coreutils"; exit 1; }

  # Termux may provide the interpreter as python or python3.
  PY=""
  if command -v python3 >/dev/null 2>&1; then PY=python3
  elif command -v python >/dev/null 2>&1; then PY=python
  fi
  [ -n "$PY" ] || { say "python missing:  pkg install python"; exit 1; }

  if [ -z "$SESSION" ]; then
    say "not paired yet: no session token in $SESSION_FILE"
    say "run the setup again and enter the pairing code"
    exit 3
  fi

  if ! ensure_device; then
    say ""
    say "No adb device yet. On the phone:"
    say "  1. Settings > About phone > Software information > tap Build number 7 times"
    say "  2. Settings > Developer options > Wireless debugging > ON"
    say "  3. Tap 'Pair device with pairing code', then in Termux run:"
    say "       adb pair 127.0.0.1:<pairing-port>    # enter the code when asked"
    say "       adb connect 127.0.0.1:<connection-port>"
    say "  4. run the setup again"
    exit 2
  fi

  [ -s "${HOME}/.bridge-url" ] && BRIDGE="$(cat "${HOME}/.bridge-url")"
  say "bridge agent up. device=$SERIAL server=$BRIDGE"
  log "agent started serial=$SERIAL server=$BRIDGE topic=${TOPIC:-none}"

  # Finish any command that a crash interrupted before polling for new
  # ones, so a phone that died mid-command does not lose it.
  recover_inflight

  while true; do
    # The status code matters: when the tunnel dies, Cloudflare answers
    # with an HTML error page, which is NOT an empty body. Checking the
    # body alone would leave the agent stuck on the dead hostname.
    body_file="${HOME}/.bridge-poll"
    # A connection error is usually transient: the tunnel's hostname may
    # have only just appeared in DNS, or the edge may drop one request.
    # Retrying a few times is quicker and far less disruptive than
    # rediscovering, which is the slow path.
    code=""
    resp=""
    attempt=1
    while [ "$attempt" -le 3 ]; do
      # $(doh_resolve_args ...) adds a DNS-over-HTTPS fallback for the
      # bridge host, so a brand new tunnel hostname still works before
      # the local resolver has cached it.
      code="$(curl -s --max-time 90 -o "$body_file" -w '%{http_code}' \
               $(doh_resolve_args "$BRIDGE") \
               -H "X-Bridge-Session: $SESSION" \
               -H "X-Bridge-Client: $CLIENT" \
               -H "X-Bridge-Instance: $INSTANCE" \
               "$BRIDGE/poll" 2>/dev/null)"
      resp=""
      [ "$code" = "200" ] && resp="$(cat "$body_file" 2>/dev/null)"
      [ "$code" = "200" ] && [ -n "$resp" ] && break
      [ "$code" = "403" ] && break
      attempt=$((attempt + 1))
      sleep 2
    done

    if [ "$code" = "403" ]; then
      log "session rejected (403); re-pairing is required"
      say "session rejected by the bridge; run the setup again to re-pair"
      exit 4
    fi

    if [ "$code" != "200" ] || [ -z "$resp" ]; then
      log "poll failed (code=$code), rediscovering"
      if discover; then
        log "rediscovered -> $BRIDGE"
      else
        sleep 5
      fi
      sleep 2
      continue
    fi

    parsed="$(parse_poll "$resp")" || { sleep 1; continue; }
    id="$(printf '%s\n' "$parsed" | sed -n 1p)"
    ctype="$(printf '%s\n' "$parsed" | sed -n 2p)"
    cargs="$(printf '%s\n' "$parsed" | sed -n '3,$p')"
    [ -z "$ctype" ] && ctype="shell"

    log "run id=$id type=$ctype args=${cargs:0:120}"

    # Never run the same command twice.
    #
    # The server re-delivers a command when the connection dropped just
    # after the command was written but before the result could be
    # posted. Re-running it would double the tap on the device, so
    # completed ids are recorded and a repeat is answered with the
    # original result instead of being executed again.
    #
    # The acknowledgement still has to be sent. An unacknowledged
    # command is handed back to the queue, so a repeat that is never
    # acknowledged would be offered over and over and would block every
    # command behind it.
    if grep -qx -- "$id" "$DONE_FILE" 2>/dev/null; then
      log "already completed id=$id, not running it again"
      post_ack "$id"
      post_result "$id" "$(cat "$HOME/.bridge-done-$id" 2>/dev/null)"
      continue
    fi

    # Take the command. The in-flight marker is written before the
    # acknowledgement, so a phone that dies right after the ack can
    # resume the command instead of losing it.
    printf '%s\n%s\n' "$ctype" "$cargs" > "$HOME/.bridge-inflight-$id" 2>/dev/null
    if ! post_ack "$id"; then
      # The command was not acknowledged, so the bridge may have handed
      # it to another phone. Running it here would run it twice.
      log "not running id=$id: it could not be acknowledged"
      rm -f "$HOME/.bridge-inflight-$id" 2>/dev/null
      continue
    fi

    execute_command "$id" "$ctype" "$cargs"

    # Keep the record bounded: the last 500 ids are enough to cover any
    # realistic re-delivery window. The saved outputs are pruned to match.
    prune_done
  done
}

# Keep the completed-command record bounded: the last 500 ids are
# enough to cover any realistic re-delivery window.
prune_done() {
  [ "$(wc -l < "$DONE_FILE" 2>/dev/null || echo 0)" -gt 500 ] || return 0
  tail -500 "$DONE_FILE" > "$DONE_FILE.tmp" 2>/dev/null \
    && mv "$DONE_FILE.tmp" "$DONE_FILE"
  for old in "$HOME"/.bridge-done-*; do
    [ -e "$old" ] || continue
    oldid="${old##*/.bridge-done-}"
    grep -qx -- "$oldid" "$DONE_FILE" 2>/dev/null || rm -f "$old"
  done
}

# Recover commands that were interrupted by a crash.
#
# The in-flight marker is written before the command is acknowledged, so
# a phone that dies mid-command leaves a marker behind. On restart the
# phone asks the bridge whether it still owns that command. If the
# bridge already gave it to another phone, the command is dropped
# instead of being run a second time.
recover_inflight() {
  local f id state ctype cargs

  for f in "$HOME"/.bridge-inflight-*; do
    [ -e "$f" ] || continue
    id="${f##*/.bridge-inflight-}"

    if grep -qx -- "$id" "$DONE_FILE" 2>/dev/null; then
      rm -f "$f"
      continue
    fi

    state="$(post_resume "$id" | "$PY" -c '
import json, sys
try:
    d = json.loads(sys.stdin.read() or "{}")
except Exception:
    print("unknown")
    sys.exit(0)
print("ours" if d.get("ok") else d.get("state", "unknown"))
' 2>/dev/null)"

    if [ "$state" != "ours" ]; then
      log "not resuming id=$id ($state); the bridge took it back"
      rm -f "$f"
      continue
    fi

    ctype="$(sed -n 1p "$f" 2>/dev/null)"
    cargs="$(sed -n '2,$p' "$f" 2>/dev/null)"
    [ -z "$ctype" ] && ctype="shell"
    log "resuming interrupted id=$id type=$ctype"
    execute_command "$id" "$ctype" "$cargs"
  done
}

main "$@"
