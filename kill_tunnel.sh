#!/usr/bin/env bash
# Kill the cloudflared tunnel process without matching the calling shell.
set -u
pids="$(pgrep -f 'cloudflared tunne[l]' || true)"
for p in $pids; do
  kill -9 "$p" 2>/dev/null && echo "killed cloudflared pid=$p"
done
[ -z "$pids" ] && echo "no cloudflared running"
