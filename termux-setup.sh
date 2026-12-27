#!/data/data/com.termux/files/usr/bin/bash
# ---------------------------------------------------------------------------
# Arena bridge - Termux configuration for a freshly paired phone.
#
# Run this INSIDE Termux on a phone that has just paired with the bridge
# (after ~/.bridge-session exists). It is idempotent: running it again
# replaces the previous Arena block instead of duplicating it.
#
# What it does:
#   1. installs a few everyday tools (nano, openssh, git, termux-tools)
#   2. writes ~/.termux/termux.properties (extra-keys row, cursor, hotkeys),
#      backing up any existing file first
#   3. adds an "# arena-bridge" block to ~/.bashrc (history, aliases,
#      bridge agent helpers, wake-lock on shell start)
#   4. takes a wake-lock now and asks Termux to reload its settings
#   5. leaves a marker (adb shell settings arena_termux_configured=1) so
#      the host can confirm the script ran to completion
# ---------------------------------------------------------------------------
set -u

say()  { printf '\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m%s\033[0m\n' "$*"; exit 1; }

command -v pkg >/dev/null 2>&1 || die "pkg not found - is this Termux?"
[ -d "$HOME/.termux" ] || mkdir -p "$HOME/.termux"

say "=== Arena Termux configuration ==="

if [ ! -f "$HOME/.bridge-session" ]; then
  warn "note: $HOME/.bridge-session not found yet."
  warn "      the bridge agent helpers will still be installed;"
  warn "      pair the bridge first if you want the agent aliases to work."
fi

# ---- 1. packages -----------------------------------------------------------
say "[1/4] installing tools (nano, openssh, git, termux-tools)..."
pkg update -y >/dev/null 2>&1
if pkg install -y nano openssh git termux-tools >/dev/null 2>&1; then
  say "      tools installed."
else
  warn "      package install reported a problem; continuing."
  warn "      you can retry with:  pkg install -y nano openssh git termux-tools"
fi

# ---- 2. termux.properties: extra-keys row, cursor, hotkeys -----------------
say "[2/4] writing $HOME/.termux/termux.properties..."
PROPS="$HOME/.termux/termux.properties"
if [ -f "$PROPS" ]; then
  bak="${PROPS}.bak.$(date +%Y%m%d-%H%M%S)"
  cp "$PROPS" "$bak" && say "      backed up previous file to $bak"
fi

cat > "$PROPS" <<'EOF'
# Arena bridge Termux configuration
# Edit freely; apply changes with:  termux-reload-settings
# A backup of the previous file is saved next to this one by termux-setup.sh.

# Extra key row above the soft keyboard: ESC, arrows, HOME/END, PgUp/PgDn, CTRL, ALT, TAB
extra-keys = [['ESC','/','-','HOME','UP','END','PGUP'],['TAB','CTRL','ALT','LEFT','DOWN','RIGHT','PGDN']]

# Block cursor, blinking
terminal-cursor-style = block
terminal-cursor-blink-rate = 800

# Back key behaves like Ctrl
back-key-behavior = control

# Session hotkeys (Ctrl+Alt+...). Volume-Down already acts as Ctrl in Termux.
shortcut.create-session = ctrl+alt+t
shortcut.next-session = ctrl+alt+n
shortcut.previous-session = ctrl+alt+p
shortcut.close-session = ctrl+alt+w
shortcut.rename-session = ctrl+alt+r
shortcut.choose-session = ctrl+alt+c
shortcut.toggle-fullscreen = ctrl+alt+f
shortcut.toggle-extra-keys = ctrl+alt+x
shortcut.toggle-keep-screen-on = ctrl+alt+k
shortcut.open-url = ctrl+alt+u
shortcut.text-edit = ctrl+alt+e
EOF
say "      written."

# ---- 3. ~/.bashrc arena block ----------------------------------------------
say "[3/4] updating $HOME/.bashrc..."
BASHRC="$HOME/.bashrc"
touch "$BASHRC"
# Remove any previous Arena block so re-running stays idempotent.
sed -i '/# >>> arena-bridge termux config >>>/,/# <<< arena-bridge termux config <<</d' "$BASHRC" 2>/dev/null

cat >> "$BASHRC" <<'EOF'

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
EOF
say "      done."

# ---- 4. permissions, wake-lock, reload, completion marker -------------------
say "[4/4] finishing up..."
chmod 600 "$HOME/.bridge-session" "$HOME/.bridge-client" 2>/dev/null
chmod +x "$HOME/.arena-bridge-agent.sh" 2>/dev/null

if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock 2>/dev/null && say "      wake-lock on."
fi

if command -v termux-reload-settings >/dev/null 2>&1; then
  termux-reload-settings 2>/dev/null && say "      Termux settings reloaded (hotkeys + extra-keys row)."
else
  warn "      termux-reload-settings not available; close and reopen Termux"
  warn "      for the hotkeys and extra-keys row to appear."
fi

# Completion marker the host can read back through adb. Best effort only:
# the rest of the setup is already done on the phone either way.
if command -v adb >/dev/null 2>&1; then
  adb shell settings put global arena_termux_configured 1 >/dev/null 2>&1
fi

say ""
say "=== DONE - Termux is configured for the Arena bridge ==="
say "New shells pick up the aliases now; run:  source ~/.bashrc"
say "Useful: bridge-status | bridge-log | bridge-restart-agent | phoneshot"
say "Hotkeys are Ctrl+Alt+<key> (see ~/.termux/termux.properties)."
