#!/usr/bin/env python3
"""Pocket Jarvis — tiny step loop over bridge_mcp (bare bones).

Order of operations per task (HANDOFF §9):
  1. Deterministic fast paths (tap by exact text, key, type, shell:) —
     no model involved, milliseconds.
  2. Otherwise a *text-only* model sees the trimmed UI tree as a
     numbered list and must reply with ONE JSON action object.
     Host validates indexes/commands before executing anything.

Model endpoint is any OpenAI-compatible API (env-configurable):
  LLM_BASE_URL  default http://127.0.0.1:11434/v1  (Ollama)
                e.g. http://127.0.0.1:1234/v1 (LM Studio),
                     http://127.0.0.1:8080/v1 (llama.cpp server),
                     https://openrouter.ai/api/v1
  LLM_MODEL     required for real runs, e.g. qwen3:1.7b / qwen3-vl:2b /
                an OpenRouter model id with tool/JSON support
  LLM_API_KEY   optional (OpenRouter etc.)

Usage:
  python3 jarvis_loop.py "tap Settings"
  python3 jarvis_loop.py "open wifi settings and turn it on" --max-steps 8
  PHONE_BACKEND=fake python3 jarvis_loop.py "tap OK" --dry-run
"""
import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bridge_mcp as bm  # noqa: E402

SYSTEM = """You are the planner for a phone-control agent. You see the current screen as a numbered list of UI elements: #index flags Class "label" center=[x,y].
Reply with ONLY one JSON object, no prose, choosing exactly one action:
{"action":"tap_index","index":N}
{"action":"tap_text","text":"exact label"}
{"action":"shell","command":"adb shell command"}
{"action":"type","text":"..."}
{"action":"key","key":"HOME"}
{"action":"swipe","x1":0,"y1":0,"x2":0,"y2":0}
{"action":"done","message":"what was accomplished"}
Prefer tap_index/tap_text over raw coordinates. Never invent indexes that are not listed. Destructive shell commands need human confirmation and will be blocked unless approved."""


class Brain:
    def __init__(self):
        self.base = os.environ.get("LLM_BASE_URL", "http://127.0.0.1:11434/v1").rstrip("/")
        self.model = os.environ.get("LLM_MODEL", "")
        self.api_key = os.environ.get("LLM_API_KEY", "")

    def _chat_once(self, messages, json_mode=True):
        body = {"model": self.model, "messages": messages, "temperature": 0}
        if json_mode:
            body["response_format"] = {"type": "json_object"}
        req = urllib.request.Request(
            self.base + "/chat/completions", data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json",
                     **({"Authorization": f"Bearer {self.api_key}"} if self.api_key else {})})
        with urllib.request.urlopen(req, timeout=300) as r:
            d = json.load(r)
        return d["choices"][0]["message"]["content"]

    def act(self, task, tree_text, history):
        if not self.model:
            raise bm.ToolError(
                "LLM_MODEL is not set (and the task matched no fast path). "
                "Set LLM_MODEL / LLM_BASE_URL, or use a fast-path task like: tap <label>")
        messages = [
            {"role": "system", "content": SYSTEM},
            {"role": "user", "content":
             f"Task: {task}\n\nCurrent screen elements:\n{tree_text}\n\n"
             f"Previous steps: {json.dumps(history[-6:], ensure_ascii=False)}"},
        ]
        try:
            raw = self._chat_once(messages, json_mode=True)
        except urllib.error.HTTPError:
            raw = self._chat_once(messages, json_mode=False)
        raw = re.sub(r"^```(?:json)?|```$", "", raw.strip(), flags=re.M).strip()
        return json.loads(raw)


def _confirm(command):
    if sys.stdin.isatty():
        return input(f"Allow destructive command?\n  {command}\n[y/N] ").strip().lower() == "y"
    return False


def execute_action(backend, action, nodes, yes_destructive, dry_run):
    kind = action.get("action")
    if kind == "tap_index":
        idx = action.get("index")
        node = bm.resolve_element(nodes, index=idx)
        desc = f"tap #{idx} {node['text'] or node['desc']!r} at {node['center']}"
        if not dry_run:
            backend.input(f"tap {node['center'][0]} {node['center'][1]}")
        return desc
    if kind == "tap_text":
        if dry_run:
            node = bm.resolve_element(nodes, text=action.get("text", ""))
            return f"(dry-run) tap text {action.get('text')!r} at {node['center']}"
        r = bm.do_tap_element(backend, text=action.get("text", ""))
        return f"tap text {action.get('text')!r} -> {r['tapped']['center']}"
    if kind == "shell":
        cmd = action.get("command", "")
        if bm.is_destructive(cmd) and not yes_destructive and not _confirm(cmd):
            raise bm.ToolError(f"blocked destructive command: {cmd}")
        out = "(dry-run) " if dry_run else ""
        if not dry_run:
            out += bm.do_shell(backend, cmd, confirm_destructive=True)
        return f"shell {cmd!r} -> {out.strip()[:200]}"
    if kind == "type":
        if not dry_run:
            bm.do_type(backend, action.get("text", ""))
        return f"type {action.get('text')!r}"
    if kind == "key":
        if not dry_run:
            bm.do_key(backend, action.get("key", ""))
        return f"key {action.get('key')}"
    if kind == "swipe":
        if not dry_run:
            bm.do_swipe(backend, int(action["x1"]), int(action["y1"]),
                        int(action["x2"]), int(action["y2"]),
                        int(action.get("duration_ms", 300)))
        return "swipe"
    raise bm.ToolError(f"unknown action {kind!r} in {action!r}")


def fast_path(task):
    """Return (description, fn) for deterministic tasks, else None."""
    t = task.strip()
    m = re.match(r"^tap\s+(?:on\s+)?(.+)$", t, re.I)
    if m:
        label = m.group(1).strip().strip("\"'")
        return (f"tap {label!r}",
                lambda b: bm.do_tap_element(b, text=label))
    m = re.match(r"^key\s+(\w+)$", t, re.I)
    if m:
        return (f"key {m.group(1)}", lambda b: bm.do_key(b, m.group(1).upper()))
    m = re.match(r"^type\s+(.+)$", t, re.I)
    if m:
        return (f"type {m.group(1)!r}", lambda b: bm.do_type(b, m.group(1)))
    m = re.match(r"^shell\s+(.+)$", t, re.I)
    if m:
        cmd = m.group(1)
        return (f"shell {cmd!r}",
                lambda b: bm.do_shell(b, cmd, confirm_destructive=True))
    return None


def run_task(task, max_steps=12, yes_destructive=False, dry_run=False, brain=None):
    backend = bm.get_backend()
    history = []

    fast = fast_path(task)
    if fast and not dry_run:
        desc, fn = fast
        result = fn(backend)
        history.append({"step": 0, "action": desc, "result": str(result)[:200]})
        return {"ok": True, "steps": history, "via": "fast-path"}

    if fast and dry_run:
        history.append({"step": 0, "action": fast[0], "result": "(dry-run)"})
        return {"ok": True, "steps": history, "via": "fast-path (dry-run)"}

    brain = brain or Brain()
    for step in range(1, max_steps + 1):
        nodes, _raw = bm.fetch_tree(backend)
        action = brain.act(task, bm.tree_lines(nodes), history)
        if action.get("action") == "done":
            history.append({"step": step, "action": "done",
                            "message": action.get("message", "")})
            return {"ok": True, "steps": history, "via": "model"}
        desc = execute_action(backend, action, nodes, yes_destructive, dry_run)
        history.append({"step": step, "action": desc})
    return {"ok": False, "steps": history, "via": "model",
            "error": f"max_steps ({max_steps}) reached"}


def main():
    ap = argparse.ArgumentParser(description="Pocket Jarvis tiny phone loop")
    ap.add_argument("task")
    ap.add_argument("--max-steps", type=int, default=12)
    ap.add_argument("--yes-destructive", action="store_true",
                    help="allow destructive shell without prompting")
    ap.add_argument("--dry-run", action="store_true",
                    help="plan/fast-path only; execute nothing on the phone")
    a = ap.parse_args()
    try:
        result = run_task(a.task, a.max_steps, a.yes_destructive, a.dry_run)
    except Exception as e:
        print(f"[jarvis] FAILED: {e}", file=sys.stderr)
        return 1
    for s in result["steps"]:
        print(f"[jarvis] step {s['step']}: {s.get('action')} {s.get('result', '')}".strip())
    print(f"[jarvis] ok={result['ok']} via={result.get('via')}")
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
