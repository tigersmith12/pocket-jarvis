#!/usr/bin/env python3
"""Pocket Jarvis — phone bridge MCP server (bare bones, stdlib only).

Exposes the Arena ADB bridge (see HANDOFF.md in this repo) as MCP tools
over stdio (newline-delimited JSON-RPC). No third-party packages: if
Pillow happens to be installed, screenshot crop/marking uses it;
otherwise those options degrade to a raw screenshot with a note.

Backends (env PHONE_BACKEND):
  bridge  HTTP to the bridge host API (default). Needs BRIDGE_TOKEN or
          BRIDGE_TOKEN_FILE (default ./TOKEN), BRIDGE_BASE
          (default http://127.0.0.1:8771).
  adb     Direct adb against a local device/emulator. ADB_SERIAL
          (default 127.0.0.1:5555), ADB_BIN (default adb).
  fake    Canned responses for hermetic tests (no server, no phone).

Design rule (HANDOFF §9): UI tree first, pixels only on demand.
"""
import base64
import json
import os
import re
import struct
import subprocess
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET

PROTOCOL = "2024-11-05"
SERVER_INFO = {"name": "pocket-jarvis-phone", "version": "0.1.0"}
MAX_TREE_NODES = 120

SAMPLE_XML = """<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<hierarchy rotation="0">
  <node index="0" text="Pocket Jarvis" resource-id="com.example:id/title" class="android.widget.TextView" clickable="false" enabled="true" bounds="[40,60][600,140]" />
  <node index="1" text="Settings" resource-id="com.example:id/row_settings" class="android.widget.LinearLayout" clickable="true" enabled="true" bounds="[40,200][1030,300]" />
  <node index="2" text="" content-desc="Search" resource-id="com.example:id/search" class="android.widget.EditText" clickable="true" enabled="true" bounds="[40,340][1030,440]" />
  <node index="3" text="OK" resource-id="com.example:id/ok1" class="android.widget.Button" clickable="true" enabled="true" bounds="[40,500][300,600]" />
  <node index="4" text="OK" resource-id="com.example:id/ok2" class="android.widget.Button" clickable="true" enabled="true" bounds="[340,500][600,600]" />
  <node index="5" text="" resource-id="" class="android.view.View" clickable="false" enabled="true" bounds="[0,0][1080,2400]" />
</hierarchy>
"""

DESTRUCTIVE_RE = re.compile(
    r"(pm\s+(uninstall|clear)|settings\s+(put|delete)|am\s+force-stop|"
    r"rm\s+-rf|reboot|install\s+-r|uninstall)",
    re.I,
)
KEY_RE = re.compile(r"^(KEYCODE_)?[A-Z0-9_]+$")
BOUNDS_RE = re.compile(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]")


class ToolError(Exception):
    pass


def is_destructive(command):
    return bool(DESTRUCTIVE_RE.search(command or ""))


# ---------------------------------------------------------------------------
# Backends: exec(type, args) -> result dict with text stdout / raw bytes
# ---------------------------------------------------------------------------

class BridgeBackend:
    name = "bridge"

    def __init__(self, base=None, token=None):
        self.base = (base or os.environ.get("BRIDGE_BASE", "http://127.0.0.1:8771")).rstrip("/")
        if not token:
            token = os.environ.get("BRIDGE_TOKEN", "")
        if not token:
            path = os.environ.get("BRIDGE_TOKEN_FILE", "TOKEN")
            try:
                with open(path) as f:
                    token = f.read().strip()
            except OSError as e:
                raise ToolError(f"bridge token not found at {path}: {e}")
        self.token = token

    def exec(self, type_, args=""):
        body = json.dumps({"type": type_, "args": args}).encode()
        req = urllib.request.Request(
            self.base + "/exec", data=body, method="POST",
            headers={"X-Bridge-Token": self.token, "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                d = json.load(r)
        except (urllib.error.URLError, TimeoutError) as e:
            raise ToolError(f"bridge unreachable at {self.base}: {e}")
        if not d.get("ok"):
            raise ToolError(d.get("stderr") or d.get("error") or "bridge command failed")
        return d

    def shell(self, command):
        return self.exec("shell", command).get("stdout", "")

    def input(self, args):
        return self.exec("input", args).get("stdout", "")

    def exec_out(self, command):
        out = self.exec("exec-out", command).get("stdout", "")
        return base64.b64decode(out) if out else b""

    def status(self):
        def get(path):
            req = urllib.request.Request(self.base + path,
                                         headers={"X-Bridge-Token": self.token})
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        return {"queue": get("/queue"), "sessions": get("/sessions")}


class AdbBackend:
    name = "adb"

    def __init__(self, serial=None, adb_bin=None):
        self.serial = serial or os.environ.get("ADB_SERIAL", "127.0.0.1:5555")
        self.adb_bin = adb_bin or os.environ.get("ADB_BIN", "adb")

    def _run(self, args, binary=False):
        cmd = [self.adb_bin]
        if self.serial:
            cmd += ["-s", self.serial]
        cmd += args
        p = subprocess.run(cmd, capture_output=True, timeout=300)
        if p.returncode != 0:
            raise ToolError((p.stderr or p.stdout).decode("utf-8", "replace").strip()
                            or f"adb exited {p.returncode}")
        return p.stdout if binary else p.stdout.decode("utf-8", "replace")

    def shell(self, command):
        return self._run(["shell", command])

    def input(self, args):
        return self._run(["shell", "input " + args])

    def exec_out(self, command):
        import shlex
        return self._run(["exec-out"] + shlex.split(command), binary=True)

    def status(self):
        return {"devices": self._run(["devices"])}


class FakeBackend:
    name = "fake"
    calls = []  # class-level log so tests can assert what executed

    def shell(self, command):
        FakeBackend.calls.append(("shell", command))
        if "uidump" in command and "cat" in command:
            return SAMPLE_XML
        if "uiautomator dump" in command:
            return "UI hierchary dumped to: /sdcard/uidump.xml\n"
        return f"FAKE-SHELL {command}\n"

    def input(self, args):
        FakeBackend.calls.append(("input", args))
        return f"FAKE-INPUT {args}\n"

    def exec_out(self, command):
        FakeBackend.calls.append(("exec-out", command))
        import zlib
        def chunk(tag, data):
            c = struct.pack(">I", len(data)) + tag + data
            return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
        idat = zlib.compress(b"\x00\x00\x00\x00\x00")
        return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")

    def status(self):
        return {"fake": True, "calls": len(FakeBackend.calls)}


def get_backend():
    kind = os.environ.get("PHONE_BACKEND", "bridge").lower()
    if kind == "adb":
        return AdbBackend()
    if kind == "fake":
        return FakeBackend()
    return BridgeBackend()


# ---------------------------------------------------------------------------
# UI tree: fetch + parse + trim (this is the default sense organ)
# ---------------------------------------------------------------------------

def _short_class(cls):
    return cls.rsplit(".", 1)[-1] if cls else ""


def parse_tree(xml_text):
    """Parse uiautomator XML into a compact, trimmed node list."""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as e:
        raise ToolError(f"could not parse UI tree XML: {e}")
    nodes = []
    for el in root.iter("node"):
        a = el.attrib
        text = (a.get("text") or "").strip()
        desc = (a.get("content-desc") or "").strip()
        clickable = a.get("clickable") == "true"
        editable = _short_class(a.get("class", "")) in ("EditText", "AutoCompleteTextView")
        m = BOUNDS_RE.match(a.get("bounds") or "")
        if not m:
            continue
        x1, y1, x2, y2 = (int(v) for v in m.groups())
        interesting = bool(text or desc or clickable or editable)
        nodes.append({
            "text": text, "desc": desc, "class": _short_class(a.get("class", "")),
            "clickable": clickable, "editable": editable,
            "bounds": [x1, y1, x2, y2],
            "center": [(x1 + x2) // 2, (y1 + y2) // 2],
            "_interesting": interesting,
        })
    # Interesting nodes first (stable), then cap. Indexes are assigned
    # AFTER trimming so they are exactly what the caller sees.
    nodes.sort(key=lambda n: 0 if n["_interesting"] else 1)
    nodes = [n for n in nodes if n["_interesting"]][:MAX_TREE_NODES]
    for i, n in enumerate(nodes):
        n["i"] = i
        del n["_interesting"]
    return nodes


def fetch_tree(backend):
    xml_text = backend.shell(
        "uiautomator dump /sdcard/uidump.xml >/dev/null 2>&1; cat /sdcard/uidump.xml")
    if "<hierarchy" not in xml_text:
        raise ToolError("UI tree dump returned no hierarchy "
                        "(secure window, game/canvas surface, or dump failed)")
    return parse_tree(xml_text), len(xml_text.encode())


def tree_lines(nodes):
    lines = []
    for n in nodes:
        flags = ("click " if n["clickable"] else "") + ("edit " if n["editable"] else "")
        label = n["text"] or n["desc"]
        lines.append(f'#{n["i"]} {flags}{n["class"]} "{label}" center={n["center"]}')
    return "\n".join(lines)


def resolve_element(nodes, text=None, desc=None, index=None, occurrence=0):
    if index is not None:
        for n in nodes:
            if n["i"] == index:
                return n
        raise ToolError(f"index {index} out of range (0..{len(nodes) - 1})")
    matches = []
    if text is not None:
        matches = [n for n in nodes if n["text"] == text] or \
                  [n for n in nodes if n["text"] and text.lower() in n["text"].lower()]
    elif desc is not None:
        matches = [n for n in nodes if n["desc"] == desc] or \
                  [n for n in nodes if n["desc"] and desc.lower() in n["desc"].lower()]
    else:
        raise ToolError("one of text, desc or index is required")
    if not matches:
        labels = [n["text"] or n["desc"] for n in nodes if n["text"] or n["desc"]][:20]
        raise ToolError(f"no element matches {text or desc!r}. Visible labels: {labels}")
    if occurrence < 0 or occurrence >= len(matches):
        raise ToolError(f"occurrence {occurrence} out of range for {len(matches)} match(es)")
    if len(matches) > 1 and occurrence == 0:
        # Ambiguous exact text: report indexes so the caller can pick one.
        exact = [n for n in matches if n["text"] == text]
        if len(exact) > 1 and text is not None:
            opts = [(n["i"], n["center"]) for n in exact]
            raise ToolError(f"ambiguous text {text!r}: matches at {opts}; "
                            "pass occurrence or index")
    return matches[occurrence]


# ---------------------------------------------------------------------------
# Tool implementations (shared by MCP dispatch and jarvis_loop.py)
# ---------------------------------------------------------------------------

def do_shell(backend, command, confirm_destructive=False):
    if is_destructive(command) and not confirm_destructive:
        raise ToolError(
            "destructive command blocked (pass confirm_destructive=true to run): "
            + command)
    return backend.shell(command)


def _int_arg(args, name):
    v = args.get(name)
    if not isinstance(v, int) or isinstance(v, bool):
        raise ToolError(f"{name} must be an integer")
    return v


def do_tap(backend, x, y):
    if x < 0 or y < 0:
        raise ToolError("tap coordinates must be >= 0")
    return backend.input(f"tap {x} {y}")


def do_swipe(backend, x1, y1, x2, y2, duration_ms=300):
    if min(x1, y1, x2, y2) < 0:
        raise ToolError("swipe coordinates must be >= 0")
    duration_ms = max(0, min(int(duration_ms), 10000))
    return backend.input(f"swipe {x1} {y1} {x2} {y2} {duration_ms}")


def do_key(backend, key):
    if not KEY_RE.match(key or ""):
        raise ToolError("key must look like HOME, BACK, ENTER or KEYCODE_HOME")
    return backend.input(f"keyevent {key}")


def do_type(backend, text):
    if not text or "\n" in text or "\r" in text:
        raise ToolError("text must be non-empty single-line text")
    return backend.input("text " + text.replace(" ", "%s"))


def do_tap_element(backend, text=None, desc=None, index=None, occurrence=0):
    nodes, _ = fetch_tree(backend)
    node = resolve_element(nodes, text=text, desc=desc, index=index,
                           occurrence=int(occurrence or 0))
    cx, cy = node["center"]
    backend.input(f"tap {cx} {cy}")
    return {"tapped": {"index": node["i"], "text": node["text"], "desc": node["desc"],
                       "class": node["class"], "center": [cx, cy]}}


def _png_size(png):
    if len(png) >= 24 and png[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", png[16:24])
    return (None, None)


def do_screenshot(backend, crop=None, marked=False):
    """Return (png_bytes, meta). Crop/marking needs Pillow if available."""
    png = backend.exec_out("screencap -p")
    w, h = _png_size(png)
    meta = {"bytes": len(png), "width": w, "height": h,
            "crop": crop, "marked": bool(marked)}
    needs_pil = bool(crop) or marked
    if not needs_pil:
        return png, meta
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        meta["note"] = "Pillow not available; returned raw screenshot"
        return png, meta
    import io
    img = Image.open(io.BytesIO(png)).convert("RGB")
    if crop:
        x0, y0, x1, y1 = (int(v) for v in crop)
        img = img.crop((max(0, x0), max(0, y0), max(0, x1), max(0, y1)))
        meta["cropped_size"] = list(img.size)
    if marked:
        try:
            nodes, _ = fetch_tree(backend)
        except ToolError:
            nodes = []
            meta["note"] = "UI tree unavailable; unmarked screenshot"
        draw = ImageDraw.Draw(img)
        for n in nodes:
            x1, y1, x2, y2 = n["bounds"]
            draw.rectangle([x1, y1, x2, y2], outline=(255, 0, 0), width=3)
            draw.text((x1 + 2, y1 + 2), str(n["i"]), fill=(255, 0, 0))
        meta["marked_nodes"] = len(nodes)
    out = io.BytesIO()
    img.save(out, format="PNG")
    return out.getvalue(), meta


# ---------------------------------------------------------------------------
# MCP surface
# ---------------------------------------------------------------------------

def _schema(props, required):
    return {"type": "object", "properties": props, "required": required}

TOOLS = [
    {"name": "phone_ui_tree",
     "description": "Get the current screen's UI element tree (trimmed): index, "
                    "text/desc, class, clickable, bounds, tap center. Default "
                    "way to 'see' the phone — tiny and exact.",
     "inputSchema": _schema({}, [])},
    {"name": "phone_tap_element",
     "description": "Tap an element by exact text, content description, or tree "
                    "index (from phone_ui_tree). Error lists candidates if "
                    "ambiguous or not found.",
     "inputSchema": _schema({
         "text": {"type": "string"}, "desc": {"type": "string"},
         "index": {"type": "integer"}, "occurrence": {"type": "integer"}},
         [])},
    {"name": "phone_shell",
     "description": "Run an adb shell command on the phone. Destructive patterns "
                    "(pm uninstall/clear, settings put/delete, force-stop, "
                    "rm -rf, install -r) require confirm_destructive=true.",
     "inputSchema": _schema({
         "command": {"type": "string"},
         "confirm_destructive": {"type": "boolean"}},
         ["command"])},
    {"name": "phone_tap",
     "description": "Tap raw screen coordinates (device pixels).",
     "inputSchema": _schema({"x": {"type": "integer"}, "y": {"type": "integer"}},
                            ["x", "y"])},
    {"name": "phone_swipe",
     "description": "Swipe/drag from (x1,y1) to (x2,y2) over duration_ms.",
     "inputSchema": _schema({
         "x1": {"type": "integer"}, "y1": {"type": "integer"},
         "x2": {"type": "integer"}, "y2": {"type": "integer"},
         "duration_ms": {"type": "integer"}}, ["x1", "y1", "x2", "y2"])},
    {"name": "phone_key",
     "description": "Send a keyevent, e.g. HOME, BACK, ENTER, KEYCODE_VOLUME_UP.",
     "inputSchema": _schema({"key": {"type": "string"}}, ["key"])},
    {"name": "phone_type",
     "description": "Type single-line text (spaces are converted for adb input).",
     "inputSchema": _schema({"text": {"type": "string"}}, ["text"])},
    {"name": "phone_screenshot",
     "description": "Take a screenshot (PNG image). On-demand fallback for "
                    "tree-blind surfaces (games/canvas). Optional crop "
                    "[x0,y0,x1,y1] and marked=true (UI indexes drawn on image).",
     "inputSchema": _schema({
         "crop": {"type": "array", "items": {"type": "integer"}},
         "marked": {"type": "boolean"}}, [])},
    {"name": "phone_status",
     "description": "Bridge queue/sessions status (or adb devices / fake info).",
     "inputSchema": _schema({}, [])},
]


def _text_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def call_tool(backend, name, args):
    args = args or {}
    if name == "phone_ui_tree":
        nodes, raw = fetch_tree(backend)
        return _text_result(json.dumps(
            {"nodes": nodes, "raw_xml_bytes": raw}, ensure_ascii=False))
    if name == "phone_tap_element":
        r = do_tap_element(backend, text=args.get("text"), desc=args.get("desc"),
                           index=args.get("index"), occurrence=args.get("occurrence", 0))
        return _text_result(json.dumps(r, ensure_ascii=False))
    if name == "phone_shell":
        out = do_shell(backend, args.get("command", ""),
                       bool(args.get("confirm_destructive", False)))
        return _text_result(out)
    if name == "phone_tap":
        return _text_result(do_tap(backend, _int_arg(args, "x"), _int_arg(args, "y")))
    if name == "phone_swipe":
        return _text_result(do_swipe(
            backend, _int_arg(args, "x1"), _int_arg(args, "y1"),
            _int_arg(args, "x2"), _int_arg(args, "y2"),
            args.get("duration_ms", 300)))
    if name == "phone_key":
        return _text_result(do_key(backend, args.get("key", "")))
    if name == "phone_type":
        return _text_result(do_type(backend, args.get("text", "")))
    if name == "phone_screenshot":
        png, meta = do_screenshot(backend, crop=args.get("crop"),
                                  marked=bool(args.get("marked", False)))
        return {"content": [
            {"type": "text", "text": json.dumps(meta)},
            {"type": "image", "data": base64.b64encode(png).decode(),
             "mimeType": "image/png"},
        ], "isError": False}
    if name == "phone_status":
        return _text_result(json.dumps(backend.status(), ensure_ascii=False, default=str))
    raise ToolError(f"unknown tool {name!r}")


def handle(req):
    method = req.get("method", "")
    params = req.get("params") or {}
    rid = req.get("id")
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": params.get("protocolVersion") or PROTOCOL,
            "capabilities": {"tools": {}},
            "serverInfo": SERVER_INFO}}
    if method.startswith("notifications/"):
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        try:
            result = call_tool(get_backend(), params.get("name", ""),
                               params.get("arguments") or {})
        except Exception as e:  # tool errors are results, not protocol errors
            result = _text_result(str(e), is_error=True)
        return {"jsonrpc": "2.0", "id": rid, "result": result}
    return {"jsonrpc": "2.0", "id": rid,
            "error": {"code": -32601, "message": f"method not found: {method}"}}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            resp = {"jsonrpc": "2.0", "id": None,
                    "error": {"code": -32700, "message": "parse error"}}
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()
            continue
        resp = handle(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
