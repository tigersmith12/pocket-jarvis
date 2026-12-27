# Handoff — Arena ADB Bridge + Jarvis/MCP project

Written 2026-12-27 (evening UTC) so a fresh agent session can take over
without re-deriving anything. **Verify live state before trusting any
value below** — tunnel hostnames rotate, the sandbox freezes between
turns, and this document is a snapshot.

**Status (2026-12-27 20:18Z):** v1 bones built on `feature/mcp-bones`;
**physical S21 MCP test PASS** — bridge restarted 20:14Z (fresh tunnel
hostnames), re-paired 20:17:55Z (same phone label, new token), then via
`bridge_mcp` tools: shell identity `SM-G998U`/14/34 in 1.4s, UI tree
11 nodes / 8.3KB raw XML in 3.7s, tap-by-text `ESC` exact-bounds tap,
HOME key, screenshots 176KB (home) / 287KB (Termux) in ~1.6–2.0s,
status clean. On top of hermetic 23/23 + loopback integration PASS.
Merged to local `main` 2026-12-27; GitHub push to pocket-jarvis
pending (user/other session). Heavier tools only after the bones
are pushed/reviewed there.

---

## 1. Verify first (run these, expect roughly this)

```bash
cd /home/user/bridge
date -u +%FT%TZ
git log --oneline -3 && git tag -l && git status --short
./bridge.sh sessions        # expect ONE session: label 346a500dcb3d, tail ec6994f4 (S21 Ultra)
./bridge.sh status          # pending should be 0
for f in TUNNEL_URL TUNNEL_URL_QUIC; do u=$(cat $f); echo "$f $u -> $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$u/health")"; done
#   ^ 530 right after a wake is NORMAL (sandbox froze, edges dropped).
#     Wait ~60s and re-check; watchdogs re-register and republish.
pgrep -af "^python3 server.py"     # bridge server (phone :8770, host :8771)
timeout 60 ./bridge.sh shell 'getprop ro.product.model; getprop ro.build.version.release'
#   ^ expect SM-G998U / 14 if the phone agent has reconnected (can take
#     ~1 min after wake; Termux must be open or be reopened on the phone)
```

If the phone doesn't answer, ask the user to open Termux on the S21 —
the `.bashrc` auto-start relaunches the agent within seconds (§5).

## 2. Live-state snapshot (2026-12-27 19:38Z)

| Item | Value |
|---|---|
| Active phone | Galaxy S21 Ultra `SM-G998U`, Android 14 (SDK 34), battery was 63% |
| Active session | label `346a500dcb3d`, token tail `ec6994f4`, paired 19:01:17Z |
| Shutdown | **DOWN as of 2026-12-27 20:18Z.** Cycle: shut down 20:01Z (revoked), restarted 20:14Z for the physical MCP test (re-paired 20:17:55Z, tail `973b5026`, PASS — see Status), then shut down again 20:18Z: queue cleared, session revoked (`sessions: []`), server + both tunnel supervisors + cloudflared stopped, ports 8770/8771 closed. Restart per §10 + fresh pairing (§10) before any use. Tunnel URL files on disk are stale leftovers; ignore until tunnels restart. |
| Main phone | Galaxy S24 Ultra `SM-S928U`, Android 17 — **revoked** (both sessions) on purpose |
| Git | `main` @ `fed8d66` "Baseline: live S21 Ultra bridge (2026-12-27)", tag `baseline-2026-12-27`, clean tree |
| GitHub | New repo **pocket-jarvis** created by the user 2026-12-27. Remote not yet added to this workspace copy (`git remote add origin <url>` when pushing). This repo + baseline tag is the canonical history being taken there. |
| Server | `python3 server.py` in `/home/user/bridge` (restart via §10) |
| Tunnels | HTTP/2 + QUIC Cloudflare quick tunnels, both published to the discovery topic; phone tries QUIC first. Hostnames rotate on restart — read `TUNNEL_URL` / `TUNNEL_URL_QUIC`, don't hardcode |
| Dropbox archive | `/arena/server side adb bridge` — refreshed 19:24Z (server.py, bridge.sh, pair_qr.py, PHONE_SETUP.md, termux-setup.sh, termux-user.properties, termux-config/*) |
| Repo bundle | `pocket-jarvis-2026-12-27.bundle` in the same Dropbox folder (full git history incl. `feature/mcp-bones`, tracked files only — no secrets). Supersedes the earlier `bridge-repo-2026-12-27.bundle`. Push with `git push <url> main feature/mcp-bones` + tag `baseline-2026-12-27`. |

## 3. Architecture

```
Android phone (Termux agent, bash+curl, + adb to itself via wireless debugging)
        ▲  long-poll, outbound only
Cloudflare quick tunnels ×2 (HTTP/2, QUIC)  ← fragile; watchdogs restart them
        ▼
server.py  :8770 phone-facing (tunnel)  ·  :8771 host-facing (127.0.0.1 ONLY)
        ▲  X-Bridge-Token (master secret, host-only)
Host CLI / future MCP server / you (the agent) on the sandbox/host machine
```

- **Discovery:** phone finds the bridge via a public ntfy topic carrying only
  `U=<url>` lines (fresh values win; phone verifies each endpoint's HMAC proof
  against a key derived from the master token, so a forged topic entry can't
  hijack it). DoH fallback for fresh hostnames with no local DNS yet.
- **Command delivery:** transactional ACK queue. A command is only removed
  from the queue when the phone ACKs receipt; in-flight markers + `/resume`
  survive crashes without double-execution; completed ids are remembered
  phone-side. See `PHONE_SETUP.md` §3.
- **Pairing:** single-use code (1h TTL) → session token in `~/.bridge-session`
  (mode 0600) on the phone. QR carries a SHORT command (294 chars) that fetches
  the real bootstrap command from a private ntfy topic and runs it.

## 4. File map (`/home/user/bridge`, all tracked unless noted)

- `server.py` — bridge server. Endpoints in §6. **Be careful editing it** (§11.3).
- `agent.sh` — phone agent (served at `GET /agent.sh`). Screenshot upload
  **must** stay file-based (`--data-binary "@file"`); see §11.5.
- `phone_setup.sh` — bootstrap served at `GET /bootstrap.sh?c=<code>`:
  installs `android-tools curl coreutils python`, walks through wireless-
  debugging adb pairing, pins `tcpip 5555`, exchanges code, starts supervisor.
- `bridge.sh` — host CLI: `shell|run|tap|swipe|key|text|shot|status|clear|
  sessions|revoke [label-or-tail]|pair|phone`.
- `pair_qr.py` — paste command + QR (`shots/pair-qr.png`, untracked).
- `run_tunnel.sh` (+`publish.py`, `kill_tunnel.sh`, `doh_resolve.sh`) — tunnel
  supervisors/watchdogs. Two instances (params `TUNNEL_PROTOCOL` etc.).
- `termux-setup.sh` — Termux config installer served at `GET /termux-setup.sh`.
- `termux-user.properties` — **user's own** properties file, served verbatim at
  `GET /termux.properties`, installed on the S21 (supersedes the generated one
  below on that phone; re-running `termux-setup.sh` overwrites it after backup).
- `termux-config/` — generated `termux.properties`, `bashrc-snippet.sh`,
  `termux.properties.user-uploaded` (verbatim copy of the user's file), `README.md`.
- Tests/harness: `audit.sh` (**⚠ §11.4**), `test_ack.sh`, `test_resume.sh`,
  `test_churn.sh`, `test_sequential.sh`, `fake_adb.sh`, `fake_phone.sh`, `restart_fake.sh`.
- Docs: `PHONE_SETUP.md` (operator manual — keep current), `ARCHIVE_NOTES.md`,
  this file.
- Untracked by design (see `.gitignore`): `TOKEN`, `PROOF_KEY`, `NTFY_TOPIC`,
  `PAIR_TOPIC`, `sessions.json`, `paircodes.json`, `TUNNEL_URL*`, `*.log`,
  `server.out`, `shots/`, `__pycache__/`.

## 5. Phone side (S21 Ultra today)

- Termux (F-Droid build) + wireless debugging ON (port pinned to 5555 by setup).
- Agent under supervisor (`~/.bridge-supervisor.pid` / `~/.bridge-agent.pid`);
  supervisor restarts crashes in 2s and exits for good on codes 3/4 (revoked/not paired).
- `.bashrc` Arena block: history, `bridge-status|bridge-log|bridge-out|
  bridge-restart-agent|bridge-stop|bridge-start|phoneshot`, `wake-on/off`,
  `termux-wake-lock` at shell start, and **auto-start**: reopening Termux after
  fully closing it relaunches the agent (~seconds). Proof: fresh-session
  screenshot after a force-stop test, agent answered.
- Live `~/.termux/termux.properties` = the **user's file** (single-row
  extra-keys with popups, `hide-soft-keyboard-on-startup=true`,
  `volume-keys=volume`, `back-key=escape`, Samsung char-input fix,
  Ctrl+T/1/2/N session shortcuts). Previous file backed up on-phone as
  `termux.properties.bak.<timestamp>`.
- Footprints measured: Termux process ~130MB RSS total (Android baseline;
  agent is marginal inside it). UI-tree dump of Termux screen = 8,132 bytes
  vs 220KB screenshot PNG — the reason §9 is tree-first.
- ADB shell on the phone **cannot** read/write Termux home (`Permission denied`;
  `run-as com.termux` → "package not debuggable"). Deliver Termux files only via
  bridge-served scripts the user runs in Termux (as with `/termux-setup.sh`
  and `/termux.properties`).

## 6. API reference (host :8771 unless noted; all require header `X-Bridge-Token: <TOKEN>`)

Phone-facing (:8770 via tunnel, header `X-Bridge-Session: <session>`):
`GET /health /poll /agent.sh /bootstrap.sh?c= /termux-setup.sh /termux.properties`,
`POST /pair /ack /resume /result`.

Host-facing:
- `POST /exec` and `POST /cmd` — body `{"type": "shell"|"input"|"exec-out", "args": "..."}`.
  `/exec` blocks for the result (server timeout 240s). `input` args are raw adb
  input strings, e.g. `tap 540 2085`, `swipe x1 y1 x2 y2 ms`, `keyevent HOME|BACK`,
  `text hello%sworld`. `exec-out` with `screencap -p` returns base64 PNG in `stdout`.
- `GET /queue` (status), `GET /sessions` (label + token_tail per session)
- `POST /clear` `{}` — drop queued commands (use after any kill-test, §11.2)
- `POST /paircode` `{}` — mint single-use code
- `POST /revoke` `{}` = **all** sessions; `{"target": "<label|client|token_tail>"}`
  = only that phone's sessions (added 2026-12-27; tested on a stale fake session
  before use). This is how the S24 was retired without touching the S21.

Bridge CLI equivalents in `bridge.sh` (tokens read from `./TOKEN`).

## 7. Security model (non-negotiables)

- Two listeners, two privileges: tunnels can only reach :8770; powerful host
  endpoints live on loopback :8771 only. Never "simplify" this split.
- Three credentials, never mixed: master `TOKEN` (host only, never sent to
  phone/published), pair codes (single-use, 1h), per-phone session tokens.
- Discovery topic carries URLs only; endpoints prove identity via HMAC proof.
- Secrets live-state files are gitignored and excluded from the Dropbox archive
  and the git bundle. **Never print/commit/upload them.** In chat, refer to
  tokens by label/tail only.
- Arena turn snapshots exclude `.git/config` (and credential paths), so repo
  identity does **not** persist: commit with
  `git -c user.name="Arena Bridge" -c user.email="bridge@localhost" commit ...`
  every time (replace with the user's real identity before any remote push).

## 8. Git + Dropbox workflow

- `main` = known-good live bridge. Work on branches (`feature/mcp-bones` next),
  merge to `main` only after tests. The live server runs from the working tree,
  so don't check out other branches without restarting it (§10).
- Commit early/often; `git diff` before every server restart.
- Dropbox `/arena/server side adb bridge` = snapshot export (manual uploads via
  connector; **never** sync a `.git/` directory through Dropbox).
- No GitHub connector available to the agent; the repo bundle in Dropbox is the
  off-box backup. Restore anywhere:
  `git clone pocket-jarvis-2026-12-27.bundle bridge && cd bridge` ← tracked files
  only; then recreate secrets per `ARCHIVE_NOTES.md`, start tunnels + server,
  re-pair the phone with `./bridge.sh phone` (§10).

## 9. NEXT PROJECT — Jarvis/MCP "bare bones" (agreed design, not yet built)

### User's hard constraints (verbatim spirit — do not violate)

- Runs on **a phone or low-end hardware**; anything that can run/emulate Android
  is the target. The **phone carries no brain** — agent only.
- **Speed/responsiveness of today, RAM optimization of 2009.** Nothing resident
  that doesn't earn its RAM. No framework ballast (no FastMCP/pydantic/httpx
  import mountains), no always-on vision model, no databases/WAL, flat files,
  overwrite-in-place temp files, trimmed data before transport/storage.
- Bare bones first; heavier tools later, separately, only if measured worth it.

### Architecture

```
Phone/emulator (agent only, or direct adb for emulators)
   ▲  backend = bridge :8771  OR  direct adb serial   ← one abstraction in our code
Brain node (Pi4 / old laptop / spare phone / later always-on host):
   bridge_mcp.py    python3 STDLIB ONLY (~150-250 lines, JSON-RPC over stdio,
                    tools/list + tools/call)              ≈15-25MB RSS, idle ~0% CPU
   jarvis loop      stdlib urllib client → any OpenAI-compatible endpoint
   LLM endpoint     env-configured: llama.cpp / Ollama (tiny GGUF, local) OR
                    OpenRouter — same code either way
```

### Tools v1 (in this order)

1. `phone_ui_tree()` — `uiautomator dump` via existing shell path, parsed
   **host-side** to a compact list: index, text, content-desc, class, clickable,
   bounds. Trim aggressively (foreground window, clickable/editable or labelled
   nodes first, cap ~100). This is the default sense organ (8KB XML → ~1-2KB).
2. `phone_tap_element(text|index)` — deterministic fast path in tool code:
   exact text/desc match → center of bounds → tap. No model involved (~ms).
3. `phone_shell / phone_tap / phone_swipe / phone_key / phone_type` — thin
   wrappers over §6.
4. `phone_screenshot()` (+ marked/Crop variants) — **on-demand fallback only**
   for tree-blind surfaces (games/canvas/camera). Native-res crop; optional
   set-of-marks numbering drawn host-side (Pillow if available, else skip).
5. `phone_status()` — queue/sessionspassthrough.

### Brain loop rules for tiny models

- Text-only model sees the trimmed numbered tree, NOT pixels, by default.
  Choosing among numbered options is reliable even at 0.6–1.7B Q4
  (~0.5–1.3GB total) — exactly the low-end budget.
- Grammar/JSON-mode constrained single-line output, e.g. `{"tap": 7}` /
  `{"shell": "..."}` / `{"done": true}`. Host validates (index exists, command
  parses) and retries once with the error attached. Never free-form tool syntax.
- Deterministic fast path (§9 tool 2, plus direct settings/intents for common
  toggles) runs **before** any model call — most steps cost 0 inference.
- Vision model (Qwen3-VL-2B/8B class or OpenRouter vision) is cold-loaded on
  the brain node only for tree-blind steps, then unloaded. Never on the phone.
- Safety: bridge token from env/0600 file only — never in prompts/logs.
  Confirm-or-deny rule for destructive shell (`pm uninstall`, `settings put/delete`,
  `force-stop`, anything sending messages/purchases): require explicit user
  confirm flag in the loop. Audit-log every tool call to a flat append-only file
  (rotate by size).
- Privacy: tree text leaves the phone by default; pixels only on demand.
  Note today's transport transits Cloudflare edges even for a local model —
  when the bridge moves to an always-on host, prefer Tailscale/WireGuard/LAN
  endpoints published through the same discovery-topic mechanism.

### Acceptance tests for v1

1. Fake phone (`fake_phone.sh` harness): tools/list, shell round-trip, queue safety.
2. Live S21: `phone_ui_tree` on Termux + Settings; `phone_tap_element` by text
   (e.g. open Settings, tap a labelled row); screenshot fallback on a canvas app.
3. Measure: RSS of `bridge_mcp.py` (`ps`), tree size before/after trim,
   step latency. Report numbers; do not merge if the bones bloat.
4. `python3 -m py_compile` everything; existing suites still pass (§12).

### Known design debt (only if asked later)

- Command queue is not client-routed: one actively polling phone at a time.
  Multi-phone routing = add `target` to exec/poll (labels are the natural key).
- GitHub: the user created **pocket-jarvis** on 2026-12-27 as a NEW repo
  (decided against merging onto any older repo). Arena has no GitHub
  connector, so pushing is user-side (or via credentials the user later
  provides). Until a remote is added in this workspace, the Dropbox
  bundle (§2) is the off-box backup — refresh it after merges.
- **Testing split (confirmed by user):** GitHub-side sessions cannot
  reach/run Cloudflare tunnels, so they do code/docs/unit work only.
  Anything needing the live bridge — server+tunnel integration, the
  fake-phone harness, physical-phone tests — is tested **in the Arena
  workspace** (this environment), on request ("test this here").
  Flow: commit/push on the GitHub side → sync a checkout here → run
  server/tunnels/tests here → report measured numbers back. Physical
  tests additionally need the §10 restart + fresh pairing (held-open).

## 10. Runbook

**Restart server** (code changes only take effect on restart):
```bash
cd /home/user/bridge
PIDS=$(pgrep -f "^python3 server.py"); for p in $PIDS; do kill $p; done; sleep 2
# then start via the start_process tool: name "Bridge server", command "python3 server.py", cwd /home/user/bridge
./bridge.sh sessions   # sessions.json persists; phone agent reconnects by itself
```
(Anchored `^python3` pattern matters: unanchored matches your own shell.)

**Tunnels:** supervisors already run (`run_tunnel.sh` ×2). After a freeze they
show 530 for ~1 min, then watchdog-restart and republish — wait and re-check
before intervening. `publish.py` keeps both URLs on the discovery topic.

**Pair a (new) phone — must hold the turn open** (sandbox freezes otherwise):
1. User installs Termux (F-Droid), runs `pkg update -y && pkg install -y curl`,
   enables wireless debugging (Build number ×7 → Developer options → Wireless debugging ON).
2. `./bridge.sh phone` → present `shots/pair-qr.png`; verify the pair topic's
   newest line carries the fresh code (fetch twice, §11.6) and `$HOME/.arena-bootstrap.sh`.
3. Hold a long foreground monitor loop polling `sessions.json` for a new label
   (up to ~25 min; code TTL 1h). User scans QR → pastes in Termux → setup asks
   pairing port (dialog) then connection port (main screen) — different ports.
4. On detection: **targeted-revoke the old phone first**
   (`./bridge.sh revoke <old-label>`) so commands can't land on the wrong device,
   then verify the new phone (shell model/version + screenshot).
5. User runs the `/termux-setup.sh` one-liner in Termux (§5); confirm via the
   `arena_termux_configured` settings marker, then delete the marker.

**Screenshots:** `./bridge.sh shot shots/name.png` (agent uploads from file;
multi-MB PNGs verified byte-identical on the physical phone).

## 11. Lessons / pitfalls (read before operating)

1. **Sandbox freeze between turns** is the dominant failure mode: processes
   pause, tunnel edges die (530), phone retries fail. Recovery on wake =
   watchdog restart + republish + agent reconnect (~1 min). Pairing therefore
   requires a held-open turn (§10). The platform preview URL needs a traffic
   token and cannot wake the sandbox from the phone.
2. **Stale queued commands re-execute.** A command whose phone dies mid-run
   (e.g. our `am force-stop com.termux` test) is re-delivered when the agent
   returns — it closed Termux on every reopen until the queue was cleared.
   After ANY test that kills the phone side: `./bridge.sh clear` immediately.
3. **Never run parallel edits to the same file.** Two same-turn `edit_file`
   calls on `server.py` raced: one edit vanished and a duplicated tail was
   appended (caught by `py_compile`). One edit per file per response, then
   `py_compile` / `bash -n` before restarting.
4. **⚠ Never run `audit.sh` against the live server.** Section 10 revokes ALL
   sessions by design. Run suites in isolated copies (as before: `/tmp/final*`
   style) or accept re-pairing afterwards.
5. **Termux has no `/tmp`** (bootstrap path is `$HOME/.arena-bootstrap.sh` —
   already fixed in `pair_qr.py`; don't regress). Likewise the agent must
   upload results from a *file* (`--data-binary "@$HOME/.bridge-result.json"`),
   never as a CLI argument — multi-MB base64 exceeds the 128KB arg limit.
6. **ntfy tail-cache lag:** immediately after publishing, `.../raw?poll=1&since=24h | tail -1`
   can briefly return the previous message. Fetch twice, seconds apart, and
   confirm the newest code before handing out a QR.
7. **Two phones paired = ambiguous commands.** Whichever agent polls gets the
   work. Retire the old phone with targeted revoke as soon as the new one pairs.
8. **Fresh tunnel hostnames** may lack local DNS answers; the DoH helpers
   (`doh_resolve.sh`) exist for this — reuse, don't reinvent.
9. Random Dice 2 control facts (1080×2340): Summon button `540,2085` auto-places
   dice; merge by dragging identical dice; Normal Co-op matches run in waves
   and can be long/carried by a teammate; there is no surrender in Settings.
   (Useful as the canonical "tree-blind canvas app" test case for §9.)

## 12. Validation history (all on record in this workspace)

- Suites green: command types 6/6 · churn 10/10 · sequential 20/10→20/20 ·
  ACK 3/3 trustworthy · crash-resume 3/3 · security audit 44/44 (isolated runs).
- Big-screenshot regression: 940,579-byte PNG through the tunnel byte-identical;
  physical screenshots up to 1,935,298 bytes.
- Physical milestones: S24 Ultra paired 18:05:40Z, re-paired 18:18:26Z with the
  screenshot fix; two Random Dice 2 Co-op matches driven by tap/swipe/screenshot;
  S21 Ultra paired 19:01:17Z (`SM-G998U`, Android 14), Termux configured
  19:09:22Z, auto-start verified 19:18Z, user `termux.properties` installed
  19:23Z (screenshot `shots/props-applied.png`).

## 13. User preferences (standing instructions)

- **Never abbreviate copy-paste strings** in user-facing messages (full commands,
  full topic names, verbatim). QR-decoded short command must equal the printed one.
- Dropbox archive folder: `arena/server side adb bridge` (connector must be ON
  in the conversation to use it; when off, say so and don't fake it).
- Saves costs RAM by default (see §9 philosophy) — when in doubt, the smaller,
  dumber, lazier implementation wins. Speed of response today; footprint of 2009.

## 14. Suggested first message to the next agent

```
Read /home/user/bridge/HANDOFF.md and PHONE_SETUP.md in full. Verify live
state per HANDOFF §1. Then cut branch feature/mcp-bones and build the v1
spec in HANDOFF §9 exactly to those constraints (stdlib-only MCP server,
tree-first vision, tiny-model loop via an OpenAI-compatible endpoint,
direct-adb backend for emulators). Test per §9 acceptance criteria, commit
in small steps, and report measured RAM/latency numbers before merging.
```
