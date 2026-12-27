#!/usr/bin/env bash
# Local helper for driving the phone through the bridge.
#
#   ./bridge.sh shell "getprop ro.build.version.release"
#   ./bridge.sh tap 500 1200
#   ./bridge.sh swipe 500 1800 500 600 300
#   ./bridge.sh key BACK
#   ./bridge.sh text "hello"
#   ./bridge.sh shot            # save a PNG to bridge/shots/ and print the path
#   ./bridge.sh shot game.png   # ... under that name
#   ./bridge.sh run <cmd...>    # raw adb shell
#   ./bridge.sh status
set -u
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOKEN="$(cat "$BASE/TOKEN")"
# The host API lives on its own loopback-only port. The Cloudflare tunnel
# points at the phone port and cannot reach this one.
LOCAL="http://127.0.0.1:${BRIDGE_HOST_PORT:-8771}"
SHOTDIR="$BASE/shots"
mkdir -p "$SHOTDIR"

post() { curl -s --max-time 300 -X POST -H "X-Bridge-Token: $TOKEN" -H "Content-Type: application/json" -d "$1" "$LOCAL/exec"; }
stdout() { python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print(sys.stdin.read()); raise SystemExit
s=d.get("stdout","")
sys.stdout.write(s if s.endswith("\n") or not s else s+"\n")
if d.get("stderr"): sys.stderr.write(d["stderr"])
if not d.get("ok"): sys.exit(1)'; }

cmd="${1:-status}"; shift || true

case "$cmd" in
  shell|run)  post "$(python3 -c 'import json,sys;print(json.dumps({"type":"shell","args":sys.argv[1]}))' "$*")" | stdout ;;
  input)      post "$(python3 -c 'import json,sys;print(json.dumps({"type":"input","args":sys.argv[1]}))' "$*")" | stdout ;;
  tap)        post "$(python3 -c 'import json,sys;print(json.dumps({"type":"input","args":"tap "+sys.argv[1]+" "+sys.argv[2]}))' "$1" "$2")" | stdout ;;
  swipe)      post "$(python3 -c 'import json,sys;print(json.dumps({"type":"input","args":"swipe "+" ".join(sys.argv[1:])}))' "$@")" | stdout ;;
  key)        post "$(python3 -c 'import json,sys;print(json.dumps({"type":"input","args":"keyevent "+sys.argv[1]}))' "$1")" | stdout ;;
  text)       post "$(python3 -c 'import json,sys;print(json.dumps({"type":"input","args":"text "+sys.argv[1].replace(" ","%s")}))' "$*")" | stdout ;;
  shot)
    name="${1:-shot-$(date -u +%H%M%S).png}"
    [ "${name##*.}" = "png" ] || name="$name.png"
    res="$(post '{"type":"exec-out","args":"screencap -p"}')"
    printf '%s' "$res" | SHOTDIR="$SHOTDIR" SHOTNAME="$name" python3 -c '
import base64,json,os,sys
d=json.load(sys.stdin)
b=d.get("stdout","")
if not b:
    print("no image data:", d.get("stderr") or d); raise SystemExit(1)
raw=base64.b64decode(b)
out=os.path.join(os.environ["SHOTDIR"], os.environ["SHOTNAME"])
open(out,"wb").write(raw)
print(out, len(raw), "bytes")
' || { echo "screenshot failed"; exit 1; }
    ;;
  status)
    curl -s --max-time 20 -H "X-Bridge-Token: $TOKEN" "$LOCAL/queue"
    echo
    ;;
  clear)
    # Throw away every command that is still waiting for a phone.
    curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" \
      -H "Content-Type: application/json" -d '{}' "$LOCAL/clear"
    echo
    ;;
  pair)
    # Mint a single-use pairing code. It is shown once, expires in an
    # hour, and is exchanged by the phone for a session token.
    res="$(curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" \
             -H "Content-Type: application/json" -d '{}' "$LOCAL/paircode")"
    code="$(printf '%s' "$res" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("code",""))' 2>/dev/null)"
    if [ -z "$code" ]; then
      echo "could not mint a pairing code: $res" >&2
      exit 1
    fi
    echo
    echo "  Pairing code:  $code"
    echo
    echo "  Type it into Termux on the phone when the setup asks for it."
    echo "  It is single-use and expires in 1 hour."
    echo
    if [ "${BRIDGE_QR:-1}" = "1" ]; then
      python3 "$BASE/pair_qr.py" "$code" 2>/dev/null || true
    fi
    ;;
  phone)
    # Print the exact one-liner to run in Termux on the phone.
    #
    # It resolves the live bridge address from the discovery topic at
    # run time, so it keeps working even after the Cloudflare tunnel
    # restarts and the hostname changes. Only the pairing code expires.
    res="$(curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" \
             -H "Content-Type: application/json" -d '{}' "$LOCAL/paircode")"
    code="$(printf '%s' "$res" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("code",""))' 2>/dev/null)"
    if [ -z "$code" ]; then
      echo "could not mint a pairing code: $res" >&2
      exit 1
    fi
    echo
    echo "  Pairing code: $code  (single-use, expires in 1 hour)"
    echo
    echo "  Paste this into Termux on the phone, or scan the QR code:"
    echo
    # The printed command and the QR payload come from the same place,
    # so they can never drift apart.
    python3 "$BASE/pair_qr.py" "$code"
    echo
    ;;
  sessions)
    curl -s --max-time 20 -H "X-Bridge-Token: $TOKEN" "$LOCAL/sessions"
    echo
    ;;
  revoke)
    # ./bridge.sh revoke            -> revoke every session
    # ./bridge.sh revoke <label>    -> revoke only that phone's sessions
    # ./bridge.sh revoke <tail>     -> same, matched by token_tail
    if [ -n "${1:-}" ]; then
      curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" -d "{\"target\":\"$1\"}" "$LOCAL/revoke"
    else
      curl -s --max-time 20 -X POST -H "X-Bridge-Token: $TOKEN" -d '{}' "$LOCAL/revoke"
    fi
    echo
    ;;
  *) echo "unknown: $cmd"; exit 1 ;;
esac
