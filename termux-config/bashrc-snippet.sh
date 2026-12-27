# >>> arena-bridge termux config >>>
HISTCONTROL=ignoredups:erasedups
HISTSIZE=5000
HISTFILESIZE=5000
EDITOR=nano

alias ll='ls -l'
alias la='ls -la'

# Bridge agent helpers (phones paired with the Arena bridge)
alias bridge-log='tail -f "$HOME/.bridge-agent.log"'
alias bridge-out='tail -f "$HOME/.bridge-agent.out"'
alias bridge-status='echo "agent: $(cat "$HOME/.bridge-agent.pid" 2>/dev/null)  supervisor: $(cat "$HOME/.bridge-supervisor.pid" 2>/dev/null)"; pgrep -af arena-bridge-agent || echo "agent not running"'
alias bridge-restart-agent='kill $(cat "$HOME/.bridge-agent.pid")'
alias bridge-stop='kill $(cat "$HOME/.bridge-supervisor.pid" "$HOME/.bridge-agent.pid" 2>/dev/null)'
alias wake-on='termux-wake-lock'
alias wake-off='termux-wake-unlock'

phoneshot() {
  local f="$HOME/Screenshot-$(date +%Y%m%d-%H%M%S).png"
  adb exec-out screencap -p > "$f" && echo "saved: $f"
}

# Start the supervised bridge agent if it is not already running.
# The supervisor restarts the agent after a crash and lets it finish a
# command it was interrupted in the middle of.
bridge-start() {
  if pgrep -f arena-bridge-agent >/dev/null 2>&1; then
    echo "bridge agent is already running"
    return 0
  fi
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
          echo "[$(date -u +%FT%TZ)] agent stopped (code $code); re-pairing is required" >>"$HOME/.bridge-agent.out"
          exit "$code"
          ;;
      esac
      echo "[$(date -u +%FT%TZ)] agent exited (code $code), restarting in 2s" >>"$HOME/.bridge-agent.out"
      sleep 2
    done
  ' _ "$HOME/.arena-bridge-agent.sh" >/dev/null 2>&1 &
  echo "bridge agent starting..."
}

# Keep Termux awake while a shell is open.
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock 2>/dev/null

# Restart the bridge agent automatically when Termux is reopened after
# being fully closed (swiped away). No-op if the agent is already running
# or this phone has not been paired yet.
if [ -f "$HOME/.arena-bridge-agent.sh" ] && [ -f "$HOME/.bridge-session" ]; then
  bridge-start >/dev/null 2>&1
fi
# <<< arena-bridge termux config <<<
