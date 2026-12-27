# Arena phone bridge — phone setup

A bridge between this workspace and a physical Android phone. You ask
me to do something on the phone, and I drive it over ADB. Written for
the Galaxy S24 Ultra (`SM-S928U`); the same flow pairs any phone with
wireless debugging, e.g. the Galaxy S21 Ultra (`SM-G998U`, Android 14)
brought into service on 2026-12-27 — after which the S24 Ultra's
sessions were revoked with `./bridge.sh revoke <label>`.

The phone runs a small agent inside Termux. The agent dials **out** to this
workspace through a Cloudflare tunnel, so no port is ever opened on your
phone and nothing on your network has to be reachable.

---

## 1. One-time setup on the phone

### Install Termux

Install **Termux** from F-Droid (the Play Store build is outdated). Open it
once so it can finish setting itself up.

### Turn on wireless debugging

1. `Settings → About phone → Software information` → tap **Build number**
   seven times to unlock developer options.
2. `Settings → Developer options → Wireless debugging` → **ON**.
3. Stay on that screen; you will need it in a moment.

### Install the bridge

In Termux, run:

```bash
pkg update -y && pkg install -y curl
```

Then paste the bootstrap command the arena host gives you. It looks like
this — the pairing code in it is unique to your session:

```bash
curl -fsSL "https://<your-bridge-host>/bootstrap.sh?c=<PAIRING-CODE>" | bash
```

On the arena host, the command is generated for you:

```bash
cd /home/user/bridge
./bridge.sh phone
```

That prints a one-time pairing code, the exact command to paste, and a QR
code (saved to `shots/pair-qr.png`). Scan the QR with the phone's camera
and the text of the command lands in the clipboard, so it can be pasted
straight into Termux.

The QR holds a short command that fetches the real command from a private
ntfy topic and runs it. A QR code has to stay small to be scanned
reliably from a phone screen, and the real command is long: it finds the
live bridge address, falls back to DNS-over-HTTPS and reports every step
as it goes. The private topic name is 128 bits of randomness, so it
cannot be guessed, and the pairing code it carries is single-use.

The pairing code is single-use and lasts an hour. The hour matters: the
setup installs `android-tools` and `python` first, and on a phone that
takes a while, so a code that expired in ten minutes would die before the
phone got around to using it.

The command finds the live bridge address by itself, so it keeps working
even if the tunnel restarts and the hostname changes. It also says what
it is doing at every step, so a failure is never a blank screen:

```
[arena] looking for the bridge...
[arena] trying https://something.trycloudflare.com
[arena] running the setup...
```

If the pairing code has been used or has expired, it says so and tells
you to run `./bridge.sh phone` on the host for a new one.

The setup script then:

1. installs `android-tools`, `curl`, `coreutils` and `python`;
2. walks you through pairing ADB to the phone itself;
3. asks for the pairing code and exchanges it for a **session token**;
4. saves that token to `~/.bridge-session` with mode `600`;
5. downloads the agent and starts it under a **supervisor**.

### The supervisor

The setup script starts the agent inside a small supervisor loop. If the
agent crashes, it is started again within a couple of seconds, and on the
way up it finishes any command it was interrupted in the middle of. Two
pid files are written:

```bash
~/.bridge-agent.pid        # the agent itself
~/.bridge-supervisor.pid   # the supervisor that restarts it
```

To stop the bridge from the phone:

```bash
kill $(cat ~/.bridge-supervisor.pid) $(cat ~/.bridge-agent.pid)
```

### Pairing ADB to itself

The setup script asks for this interactively. If you would rather do it by
hand:

```bash
adb pair 127.0.0.1:<pairing-port>     # port shown in the "Pair device with pairing code" dialog
adb connect 127.0.0.1:<connection-port>  # port shown on the main Wireless debugging screen
```

> Pairing and connecting use **different ports**. Read each one from the
> screen it is shown on.
>
> Prefer not to use a PC? On the phone itself, `127.0.0.1` is the phone's
> own loopback, so this works with no other machine involved.

---

## 2. Using it

Keep Termux running. `termux-wake-lock` stops Android from sleeping it.

From here, just ask in the chat:

- *"take a screenshot of my phone"*
- *"tap the start button"*
- *"swipe up on the home screen"*
- *"what is the Android version?"*

---

## 3. How the security works

The bridge runs two services with **separate privileges**:

| Port | Bound to | Reachable via tunnel | Purpose |
|------|----------|---------------------|---------|
| 8770 | `0.0.0.0` | **yes** | phone-facing: poll for work, post results, pair |
| 8771 | `127.0.0.1` | **no** | host-facing: run commands, mint pairing codes |

The split matters: `cloudflared` runs on this machine and connects to the
origin from `127.0.0.1`, so a request arriving through the tunnel is
*indistinguishable from a local one* by peer address. Putting the powerful
endpoints on a port the tunnel never points at makes them genuinely
unreachable from the internet.

### Credentials

There are three, and they never mix:

- **The master token** lives only in `/home/user/bridge/TOKEN` on this
  host. It authorises the host API on port 8771. It is never sent to the
  phone and never published anywhere.
- **A pairing code** is single-use and expires after 10 minutes. It is
  shown once, on the host, and typed by you into the phone.
- **A session token** is minted per phone by `POST /pair`. The phone keeps
  it in `~/.bridge-session` (mode `600`) and uses it for every request
  afterwards.

Restarting the agent reuses the stored session, so a restart never
invalidates the phone's access.

### The discovery topic carries no secret

The phone finds this workspace through a fixed ntfy topic, because the
Cloudflare hostname changes every time the tunnel restarts. That topic
contains **only the endpoint URL**:

```
U=https://something.trycloudflare.com
```

No token, no session credential, no pairing code. Reading the topic tells
you a hostname and nothing else.

### A hostile topic entry cannot hijack the phone

Anyone able to publish to the topic could try to point the phone at their
own server. The phone refuses to switch to an endpoint that cannot prove
it is the real bridge: every endpoint returns a **proof**, an HMAC of the
discovery topic keyed by the master token. The phone carries the expected
proof and checks it before switching. A forged endpoint cannot produce it.

### Revoking access

```bash
./bridge.sh revoke            # invalidate every session token
./bridge.sh revoke <label>    # invalidate only that phone's sessions
./bridge.sh revoke <tail>     # same, matched by token_tail from /sessions
./bridge.sh sessions          # list the sessions that exist
```

Revoking kills the phone's access until you pair again with a fresh code.
The targeted form (`POST /revoke` with `{"target": ...}` on the host port
only) revokes every session belonging to one phone — matched by label,
client id or token tail — and leaves other paired phones untouched. That
is how a replacement phone is brought into service: pair the new phone,
then `./bridge.sh revoke <old-phone-label>` so commands cannot be picked
up by the wrong device while both are paired.

### Configuring Termux on a freshly paired phone

After pairing, the phone can download a Termux configuration installer
from the bridge (session token required, same as `/agent.sh`):

```bash
for u in $(curl -fsSL --max-time 30 'https://ntfy.sh/<discovery-topic>/raw?poll=1&since=24h' | grep -oE 'https://[^ ]+' | tac); do curl -fsSL --max-time 60 -H "X-Bridge-Session: $(cat $HOME/.bridge-session)" "$u/termux-setup.sh" -o $HOME/termux-setup.sh && break; done; bash $HOME/termux-setup.sh
```

`termux-setup.sh` (in this workspace, with the standalone config files in
`termux-config/`) is idempotent and:

1. installs `nano`, `openssh`, `git`, `termux-tools`;
2. writes `~/.termux/termux.properties` — extra-keys row (ESC / HOME /
   arrows / PgUp/PgDn / CTRL / ALT / TAB), blinking block cursor,
   Ctrl+Alt session hotkeys (T new, N/P next/previous, W close, R rename,
   C choose, F fullscreen, X toggle extra keys, K keep-screen-on, U URL,
   E text edit) — backing up any previous file first;
3. adds an `# arena-bridge` block to `~/.bashrc`: history settings,
   `ll`/`la`, `bridge-status`, `bridge-log`, `bridge-out`,
   `bridge-restart-agent`, `bridge-stop`, `bridge-start` (the supervisor
   loop), `phoneshot`, `wake-on`/`wake-off`, a `termux-wake-lock` on
   shell start, and an auto-start call (`bridge-start`, guarded on the
   agent and session files existing) so **closing Termux completely and
   reopening it brings the bridge back by itself** within a few seconds.
   Pressing Home / switching apps never stops the agent either way.

   Caution learned the hard way: a command whose phone dies mid-execution
   (e.g. `am force-stop com.termux`) is re-delivered when the agent next
   starts, so it would run again on every reopen. After any test that
   kills the phone side, run `./bridge.sh clear` before reopening.
4. tightens permissions on `~/.bridge-session`/`~/.bridge-client`,
   takes a wake-lock, runs `termux-reload-settings`, and leaves a
   completion marker the host can read back over the bridge:
   `adb shell settings get global arena_termux_configured` → `1`
   (the host deletes the marker after checking it).

### A command is never lost and never runs twice

Writing a command into a socket is not proof that it arrived: the kernel
accepts the bytes even when the phone is already gone. So the phone
**acknowledges** each command the moment it receives it, and only then
does the server take the command off the queue.

- A command that is written but never acknowledged is handed back to the
  queue after 30 seconds and given to the next phone.
- A phone that dies mid-command leaves an in-flight marker behind. When
  it comes back it asks the bridge whether it still owns that command. If
  the bridge already gave it to somebody else, the phone drops it instead
  of running it a second time.
- Completed command ids are recorded on the phone, so a re-delivered
  command is answered with the original result rather than executed again.
- The supervisor restarts a crashed agent, which is what makes the
  in-flight recovery actually happen.
- The phone never runs a command it could not acknowledge, because the
  bridge may already have handed it to another phone.

### The tunnel is the fragile part

The Cloudflare quick tunnel is the piece that breaks, so it is watched:

- Two tunnels run side by side, one over **HTTP/2** and one over
  **QUIC**, and both hostnames are published so the phone can try
  either. A quick tunnel makes a single connection to Cloudflare's
  edge, so one dropped connection is a total outage until it
  re-registers — and re-registering to the same unhealthy edge can
  fail for minutes at a time. Two independent tunnels to different
  edges mean both would have to be down at once for the bridge to be
  unreachable, and a tunnel process that is simply restarted picks a
  different edge and usually comes straight back.
- A new hostname is only published once it actually answers, so the
  discovery topic never sends the phone to an address that is not up yet.
- The previous hostname stays published until the new one is confirmed
  live, so the topic never has a hole in it.
- A watchdog restarts a tunnel after about a minute of failed checks,
  because a fresh cloudflared process re-registers in seconds while a
  struggling one can take minutes. It never touches a tunnel that has
  only just started, because a new hostname can be missing from DNS for
  a while and a young tunnel needs a moment to come up.

---

## 4. Troubleshooting

**"session rejected by the bridge"** — the session was revoked or expired.
Run `./bridge.sh pair` on the host and re-run the bootstrap on the phone.

**"No adb device yet"** — wireless debugging was turned off, which resets
the ports. Re-enable it and run `adb connect 127.0.0.1:<port>` again.

**Commands time out** — the phone's Termux session probably died. The
supervisor restarts the agent by itself, but you can check and restart it
by hand:

```bash
cat ~/.bridge-agent.pid ~/.bridge-supervisor.pid   # what is running
kill $(cat ~/.bridge-agent.pid)                   # the supervisor restarts it
```

**Commands pile up with no phone connected** — clear the queue on the host:

```bash
./bridge.sh clear
```

**Logs**

```bash
tail -f ~/.bridge-agent.log      # what the agent is doing
tail -f ~/.bridge-agent.out      # startup errors
```

On the host:

```bash
tail -f /home/user/bridge/server-trace.log   # every command and result
tail -f /home/user/bridge/tunnel.log         # tunnel lifecycle
```

**Checking the bridge from the host**

```bash
cd /home/user/bridge
./bridge.sh status      # queue depth and recent history
./bridge.sh shell "getprop ro.build.version.release"
./bridge.sh shot        # save a PNG into shots/
```

---

## 5. Notes and limits

- **This is remote command execution, not a sandbox.** An approved session
  can run anything ADB can, including installing apps, reading device
  state and capturing the screen. Use a device you are willing to have
  driven.
- ADB does not grant root.
- Screenshots come back black for apps that set `FLAG_SECURE` (some banking
  and DRM apps). That is an Android restriction; capturing those screens
  needs root or a hooking framework.
- The Cloudflare tunnel is a free quick tunnel, so the hostname is
  temporary and the URL changes when the tunnel restarts. The phone
  rediscovers the new address by itself through the ntfy topic — you do
  not need to touch the phone when that happens.
- Keep the phone's developer options and wireless debugging off when you
  are not actively using the bridge.
