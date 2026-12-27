#!/usr/bin/env python3
"""Hermetic tests for the pocket-jarvis bones (bridge_mcp + jarvis_loop).

No server, no tunnels, no phone: PHONE_BACKEND=fake.
Run:  python3 test_bones.py
"""
import json
import os
import resource
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
os.environ["PHONE_BACKEND"] = "fake"

import bridge_mcp as bm  # noqa: E402

FAILURES = []


def check(name, cond, extra=""):
    print(f"{'PASS' if cond else 'FAIL'}: {name} {extra}")
    if not cond:
        FAILURES.append(name)


def expect_error(name, fn):
    try:
        fn()
    except bm.ToolError as e:
        check(name, True, f"({str(e)[:80]})")
        return str(e)
    check(name, False, "(no error raised)")
    return ""


b = bm.FakeBackend()
bm.FakeBackend.calls.clear()

# --- tree parsing ---------------------------------------------------------
nodes, raw = bm.fetch_tree(b)
check("tree parses", len(nodes) >= 4, f"({len(nodes)} nodes, raw {raw}B)")
settings = [n for n in nodes if n["text"] == "Settings"]
check("finds Settings node", bool(settings) and settings[0]["clickable"])
if settings:
    check("Settings center is bounds midpoint",
          settings[0]["center"] == [535, 250], f"({settings[0]['center']})")
check("empty unlabelled node trimmed", all(n["text"] or n["desc"] or n["clickable"] for n in nodes))

# --- element resolution ---------------------------------------------------
r = bm.do_tap_element(b, text="Settings")
check("tap_element by text", r["tapped"]["center"] == [535, 250], f"({r})")
bm.FakeBackend.calls.clear()
bm.do_tap_element(b, index=0)
check("tap_element by index taps input", any(c[0] == "input" for c in bm.FakeBackend.calls))
expect_error("ambiguous OK without occurrence raises",
             lambda: bm.do_tap_element(b, text="OK"))
r = bm.do_tap_element(b, text="OK", occurrence=1)
check("occurrence=1 picks second OK", r["tapped"]["center"] == [470, 550], f"({r['tapped']})")
expect_error("missing text raises with visible labels",
             lambda: bm.do_tap_element(b, text="NoSuchButton"))

# --- destructive guard ------------------------------------------------------
expect_error("force-stop blocked without confirm",
             lambda: bm.do_shell(b, "am force-stop com.termux"))
out = bm.do_shell(b, "am force-stop com.termux", confirm_destructive=True)
check("force-stop allowed with confirm", "FAKE-SHELL" in out)
check("normal shell passes", "FAKE-SHELL" in bm.do_shell(b, "echo hi"))

# --- screenshot (fake 1x1 PNG) ---------------------------------------------
png, meta = bm.do_screenshot(b)
check("screenshot returns PNG bytes", png[:8] == b"\x89PNG\r\n\x1a\n" and meta["bytes"] > 0,
      f"({meta})")

# --- MCP protocol over stdio -------------------------------------------------
def mcp_run(requests):
    inp = "\n".join(json.dumps(r) for r in requests) + "\n"
    p = subprocess.run(
        [sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "bridge_mcp.py")],
        input=inp, capture_output=True, text=True, timeout=60,
        env={**os.environ, "PHONE_BACKEND": "fake"})
    return [json.loads(line) for line in p.stdout.splitlines() if line.strip()]

resps = mcp_run([
    {"jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": {"protocolVersion": "2024-11-05", "capabilities": {}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
     "params": {"name": "phone_shell", "arguments": {"command": "echo bones"}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
     "params": {"name": "phone_ui_tree", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
     "params": {"name": "phone_tap_element", "arguments": {"text": "Settings"}}},
    {"jsonrpc": "2.0", "id": 6, "method": "tools/call",
     "params": {"name": "nope_tool", "arguments": {}}},
])
by_id = {r.get("id"): r for r in resps}
check("initialize replies", by_id.get(1, {}).get("result", {}).get("serverInfo", {}).get("name") == "pocket-jarvis-phone")
tools = by_id.get(2, {}).get("result", {}).get("tools", [])
names = [t["name"] for t in tools]
check("tools/list has v1 tools",
      all(n in names for n in ("phone_ui_tree", "phone_tap_element", "phone_shell",
                               "phone_screenshot", "phone_status")), f"({names})")
check("tools/call shell round-trips",
      "FAKE-SHELL echo bones" in by_id.get(3, {}).get("result", {}).get("content", [{}])[0].get("text", ""))
tree_text = by_id.get(4, {}).get("result", {}).get("content", [{}])[0].get("text", "")
check("tools/call ui_tree returns nodes", '"Settings"' in tree_text)
check("tools/call tap_element taps",
      "535" in by_id.get(5, {}).get("result", {}).get("content", [{}])[0].get("text", ""))
check("unknown tool isError result",
      by_id.get(6, {}).get("result", {}).get("isError") is True)

# --- jarvis fast path ---------------------------------------------------------
import jarvis_loop  # noqa: E402
bm.FakeBackend.calls.clear()
r = jarvis_loop.run_task("tap Settings")
check("jarvis fast-path tap text", r["ok"] and r["via"] == "fast-path" and
      any(c == ("input", "tap 535 250") for c in bm.FakeBackend.calls), f"({r})")
r = jarvis_loop.run_task("key HOME")
check("jarvis fast-path key", r["ok"] and any(c == ("input", "keyevent HOME") for c in bm.FakeBackend.calls))

# --- jarvis model path (stub brain, dry-run must execute nothing) --------------
class StubBrain:
    def __init__(self):
        self.calls = 0

    def act(self, task, tree_text, history):
        self.calls += 1
        if self.calls == 1:
            return {"action": "tap_index", "index": 1}
        return {"action": "done", "message": "stub done"}


bm.FakeBackend.calls.clear()
r = jarvis_loop.run_task("do a stub task", dry_run=True, brain=StubBrain())
inputs = [c for c in bm.FakeBackend.calls if c[0] == "input"]
check("model path dry-run executes no taps", r["ok"] and not inputs,
      f"(steps={len(r['steps'])}, inputs={inputs})")

# --- footprint ---------------------------------------------------------------
rss_kb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
check("interpreter+modules RSS sane (<80MB)", rss_kb < 80 * 1024, f"({rss_kb // 1024}MB)")

print()
if FAILURES:
    print(f"{len(FAILURES)} FAILURE(S): {FAILURES}")
    sys.exit(1)
print("ALL PASS")
