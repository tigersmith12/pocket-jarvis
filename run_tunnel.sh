#!/usr/bin/env bash
# Keeps a Cloudflare quick tunnel pointed at the bridge server and publishes
# the current endpoint to the discovery topic.
#
# A quick tunnel's hostname changes whenever cloudflared restarts, so the
# endpoint is published to a stable ntfy topic. The phone reads that topic
# whenever its connection breaks, so a tunnel restart heals itself without
# anyone touching the phone.
#
# Three things matter for reliability here:
#
#   * HTTP/2 is used instead of the default QUIC. QUIC runs over UDP and
#     kept timing out in this sandbox ("no recent network activity"),
#     which left the published URL pointing at a dead hostname for
#     minutes. HTTP/2 runs over TCP and is far steadier here.
#
#   * A new hostname is only published once it actually answers. The
#     topic is read newest-first, so advertising a hostname that is not
#     reachable yet would send the phone to a dead address and stop it
#     from trying the older ones that still work.
#
#   * The previous URL stays in place until the new one is confirmed
#     live, so the discovery topic never has a hole in it.
#
# Two instances of this script run side by side, one per protocol
# (HTTP/2 and QUIC), each with its own log, URL file and metrics port.
# A quick tunnel makes a single edge connection (ha-connections:1), so
# one dropped connection is a total outage until it re-registers, and
# re-registering to the same unhealthy edge can fail for minutes. Two
# independent tunnels to two different edges make it very unlikely that
# both are down at once, and the phone tries every published hostname.
# publish.py puts both URLs in the discovery topic.
set -u
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CF="${CF_BIN:-/tmp/cloudflared}"
PORT="${BRIDGE_PORT:-8770}"
LOG="${TUNNEL_LOG:-$BASE/tunnel.log}"
URL_FILE="${TUNNEL_URL_FILE:-$BASE/TUNNEL_URL}"
CF_METRICS="${CF_METRICS:-}"
PROTO="${TUNNEL_PROTOCOL:-http2}"

mkdir -p "$BASE"
[ -x "$CF" ] || { echo "cloudflared missing at $CF" >&2; exit 1; }

publish() {
  local url="$1"
  [ -z "$url" ] && return
  printf '%s' "$url" > "$URL_FILE"
  python3 "$BASE/publish.py" >>"$LOG" 2>&1
}

# Is the endpoint actually answering?
alive() {
  local url="$1" host ip
  [ -n "$url" ] || return 1
  host="${url#https://}"; host="${host%%/*}"
  ip="$(curl -fsS -m 8 -H 'accept: application/dns-json' \
          "https://cloudflare-dns.com/dns-query?name=$host&type=A" 2>/dev/null \
        | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | head -1)"
  if [ -n "$ip" ]; then
    curl -fsS -m 8 --resolve "$host:443:$ip" -o /dev/null "$url/health" 2>/dev/null
  else
    curl -fsS -m 8 -o /dev/null "$url/health" 2>/dev/null
  fi
}

# ntfy caches messages for 12h, so republish periodically to make sure the
# discovery topic is never empty when the phone needs to re-find us.
(
  while true; do
    sleep 900
    [ -s "$URL_FILE" ] && python3 "$BASE/publish.py" >>"$LOG" 2>&1
  done
) &

# Watchdog: if the published endpoint stops answering for a sustained
# period, replace it.
#
# It has to be patient. A brand new hostname can be missing from DNS for
# a minute, and cloudflared needs a moment to come up. Killing the
# tunnel during either of those windows changes a working hostname for
# no reason, and the phone then has to rediscover. So the endpoint has
# to be dead for several checks in a row, and the tunnel must be old
# enough to have finished starting up.
(
  misses=0
  while true; do
    sleep 20
    if alive "$(cat "$URL_FILE" 2>/dev/null)"; then
      misses=0
      continue
    fi
    misses=$((misses + 1))
    [ "$misses" -lt 3 ] && continue

    # Do not disturb a tunnel that has only just started.
    cfpid="$(pgrep -f "[c]loudflared tunnel.*--protocol $PROTO" | head -1)"
    if [ -n "$cfpid" ]; then
      age=$(( $(date +%s) - $(stat -c %Y "/proc/$cfpid" 2>/dev/null || echo 0) ))
      if [ "$age" -lt 120 ]; then
        echo "--- $(date -u +%FT%TZ) endpoint down, but the tunnel is only ${age}s old, waiting ---" >>"$LOG"
        misses=0
        continue
      fi
    fi

    echo "--- $(date -u +%FT%TZ) endpoint down for 3 checks, restarting the tunnel ---" >>"$LOG"
    pkill -f "[c]loudflared tunnel.*--protocol $PROTO" 2>/dev/null
    misses=0
  done
) &

while true; do
  echo "--- starting tunnel $(date -u +%FT%TZ) ---" >>"$LOG"

  # Only look for URLs appended AFTER this point, so a hostname from an
  # earlier run is never reused. The previous URL stays published until
  # the new one is confirmed live.
  LOGPOS="$(wc -c < "$LOG")"

  if [ -n "$CF_METRICS" ]; then
    CFCMD=("$CF" tunnel --url "http://127.0.0.1:${PORT}" --no-autoupdate \
             --protocol "$PROTO" --metrics "$CF_METRICS")
  else
    CFCMD=("$CF" tunnel --url "http://127.0.0.1:${PORT}" --no-autoupdate \
             --protocol "$PROTO")
  fi
  "${CFCMD[@]}" >>"$LOG" 2>&1 &
  CF_PID=$!

  url=""
  for _ in $(seq 1 90); do
    url="$(tail -c "+$((LOGPOS + 1))" "$LOG" 2>/dev/null \
           | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1)"
    if [ -n "$url" ]; then
      break
    fi
    sleep 1
  done

  if [ -n "$url" ]; then
    # Wait for the new hostname to answer before advertising it.
    ready=""
    for _ in $(seq 1 30); do
      if alive "$url"; then ready="$url"; break; fi
      sleep 2
    done
    if [ -n "$ready" ]; then
      publish "$ready"
      echo "tunnel: $ready"
    else
      echo "tunnel: $url did not answer, keeping the previous URL" >>"$LOG"
    fi
  else
    echo "tunnel: no hostname appeared in the log" >>"$LOG"
  fi

  wait "$CF_PID"
  echo "--- tunnel died, restarting ---" >>"$LOG"
  sleep 3
done
