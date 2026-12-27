# Termux configuration for bridge phones

Created by `../termux-setup.sh`, which the phone downloads from the bridge
after pairing (`GET /termux-setup.sh`, session token required) and runs
inside Termux. The script is idempotent and backs up any existing
`~/.termux/termux.properties` before replacing it.

## Files

- `termux.properties` — written to `~/.termux/termux.properties`
  - extra-keys row: `ESC / - HOME UP END PGUP` / `TAB CTRL ALT LEFT DOWN RIGHT PGDN`
  - blinking block cursor, Back key behaves like Ctrl
  - Ctrl+Alt hotkeys: `t` new session, `n`/`p` next/previous, `w` close,
    `r` rename, `c` choose, `f` fullscreen, `x` toggle extra keys,
    `k` toggle keep-screen-on, `u` open URL, `e` text edit
  - apply edits with `termux-reload-settings`
- `bashrc-snippet.sh` — appended to `~/.bashrc` between
  `# >>> arena-bridge termux config >>>` / `# <<< arena-bridge termux config <<<`
  markers (re-running the setup replaces the old block)
  - history settings, `EDITOR=nano`, `ll`/`la` aliases
  - `bridge-log`, `bridge-out`, `bridge-status`, `bridge-restart-agent`,
    `bridge-stop`, `bridge-start` (supervisor loop, incl. crash recovery)
  - `phoneshot` (saves a PNG via `adb exec-out screencap -p`)
  - `wake-on` / `wake-off`; takes `termux-wake-lock` when a shell starts
- `../termux-setup.sh` — the self-contained installer (packages:
  `nano openssh git termux-tools`; embeds the two files above verbatim)
  - leaves marker: `adb shell settings put global arena_termux_configured 1`
    so the host can confirm completion over the bridge

## Applying by hand (no bridge download)

```bash
cp termux.properties ~/.termux/termux.properties
cat bashrc-snippet.sh >> ~/.bashrc
termux-reload-settings
source ~/.bashrc
```

## User-supplied properties (installed 2026-12-27 on the S21 Ultra)

`termux.properties.user-uploaded` is the user's own file, copied verbatim
to the phone via the bridge endpoint `GET /termux.properties`
(served from `../termux-user.properties`, session token required):

```bash
curl -fsSL -H "X-Bridge-Session: $(cat $HOME/.bridge-session)" \
  "<bridge-url>/termux.properties" -o $HOME/.termux/termux.properties
termux-reload-settings
```

Note: `../termux-setup.sh` still embeds the *generated* properties above.
Re-running it overwrites the live `termux.properties` (after backing it
up to `termux.properties.bak.<timestamp>`), so re-install the user file
afterwards if the user's version should stay live.
