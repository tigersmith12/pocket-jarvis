# Pocket Jarvis

A low-resource ADB phone bridge with an MCP tool layer for
Jarvis-style local agents. The phone carries no brain — a tiny
Termux agent executes commands; the intelligence (such as it is)
lives on whatever cheap hardware you point at it.

Design rule: **the responsiveness of today, the RAM discipline of
2009.** Bare bones first; heavier tools only when measured worth it.
See `HANDOFF.md` §9 for the full spec and constraints.

## What's here

- `server.py` — bridge server: tunnel-facing API (:8770), loopback-only
  host API (:8771), pairing/sessions, acknowledged command queue with
  crash resume, targeted per-phone revoke. See `PHONE_SETUP.md`.
- `agent.sh` / `phone_setup.sh` — the phone side (Termux). Pairing via
  QR + short bootstrap-is-fetched command; supervisor restarts crashes;
  `.bashrc` auto-start brings the agent back when Termux reopens.
- `bridge_mcp.py` — **stdlib-only MCP server** (no pip dependencies)
  exposing the phone as tools over stdio JSON-RPC. Backends:
  `bridge` (default, via the host API), `adb` (direct, for emulators),
  `fake` (hermetic tests).
- `jarvis_loop.py` — tiny step loop: deterministic fast paths first
  (`tap <label>`, `key <KEY>`, `type …`, `shell …`), otherwise a
  text-only model chooses numbered UI-tree elements with one
  grammar-constrained JSON action per step. Talks to any
  OpenAI-compatible endpoint (local llama.cpp/Ollama or OpenRouter).
- `termux-setup.sh`, `termux-config/` — Termux configuration
  (hotkeys, extra-keys, agent aliases, wake-lock).
- Test suites: `test_bones.py` (hermetic), `fake_phone.sh` harness,
  `test_ack.sh`, `test_resume.sh`, `test_churn.sh`, `test_sequential.sh`,
  `audit.sh` (⚠ isolated copies only — its revoke test kills live sessions).

## Vision, on a budget

The default sense organ is the **UI tree**, not pixels:
`uiautomator dump` trimmed host-side to ~1–2KB of numbered elements.
`phone_tap_element` resolves labels to exact bounds — no model, no
guessing. Screenshots are on-demand fallback for tree-blind surfaces
(games/canvas), with optional crop/marking when Pillow is available.

Measured here: server+stdlib modules ≈30MB RSS in the test harness;
a Termux screen's raw UI XML was 8,132 bytes vs 220KB for its PNG.

## Quick start (MCP)

```bash
export PHONE_BACKEND=bridge                 # or adb / fake
export BRIDGE_TOKEN_FILE=/path/to/bridge/TOKEN
python3 bridge_mcp.py                       # speaks MCP over stdio
```

Any MCP host can launch it, e.g.:

```json
{"mcpServers": {"pocket-jarvis-phone": {
  "command": "python3", "args": ["bridge_mcp.py"],
  "env": {"PHONE_BACKEND": "bridge", "BRIDGE_TOKEN_FILE": "/path/to/TOKEN"}}}}
```

Tools: `phone_ui_tree`, `phone_tap_element`, `phone_shell`
(destructive patterns need explicit confirmation), `phone_tap`,
`phone_swipe`, `phone_key`, `phone_type`, `phone_screenshot`,
`phone_status`.

## Tests

```bash
python3 test_bones.py        # hermetic: fake backend, no phone/server
python3 -m py_compile server.py bridge_mcp.py jarvis_loop.py
```

Live-loopback integration (real server + real agent + fake adb) and
physical-phone verification are described in `HANDOFF.md` §9/§12.
Note: GitHub-side sessions cannot reach Cloudflare tunnels — live
bridge testing happens in the Arena workspace. See `HANDOFF.md` §8.

## Status

Bare bones built on branch `feature/mcp-bones` (2026-12-27):
hermetic tests and loopback integration pass. Physical-phone
verification of the MCP layer (re-pair S21 Ultra, held-open) is the
next step before merging to `main`. Heavier tools later, separately.
