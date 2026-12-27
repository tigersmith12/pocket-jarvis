#!/usr/bin/env python3
"""
ADB bridge server.

The phone runs agent.sh inside Termux and long-polls this server through a
Cloudflare tunnel (the phone is behind NAT, so it dials out; we never dial in).

    phone-facing (through the tunnel)
        GET  /health         liveness + an unforgeable server proof
        GET  /bootstrap.sh   pairing bootstrap (requires a pairing code)
        POST /pair           exchange a pairing code for a session token
        GET  /agent.sh       the agent script (requires a session token)
        GET  /poll           long-poll for the next command
        POST /result         hand back a result

    host-facing (localhost, inside the sandbox)
        POST /exec           {type,args} -> run and wait for the result
        POST /cmd            {type,args} -> enqueue only, returns an id
        GET  /queue          pending depth + recent ids
        POST /paircode       mint a single-use pairing code (host only)

SECURITY MODEL

There are two kinds of credential and they never mix:

  * the master token lives only in TOKEN on this host. It authorises the
    host-facing endpoints and is never published to the phone or the
    discovery topic.
  * a session token is minted per phone by POST /pair, which requires a
    single-use pairing code that the human types into Termux. The phone
    keeps it in ~/.bridge-session (mode 0600) and uses it for every
    request afterwards.

The discovery topic carries the endpoint URL and nothing else. A session
token is therefore never written to ntfy, and a phone that is rediscovered
keeps the session it already paired with.

Because anyone able to publish to the discovery topic could otherwise point
the phone at a hostile endpoint, every endpoint publishes a "proof": an
HMAC of the discovery topic keyed by the master token. The phone carries
the expected proof in its agent script and refuses to switch to a candidate
endpoint whose proof does not match.
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.path.dirname(os.path.abspath(__file__))
SHOTS = os.path.join(BASE, "shots")
os.makedirs(SHOTS, exist_ok=True)

TOKEN = open(os.path.join(BASE, "TOKEN")).read().strip()

# A separate key for proving "this really is the bridge". It is distinct
# from the master token so that rotating the master token does not
# invalidate proofs already carried by paired phones.
PROOF_KEY_FILE = os.path.join(BASE, "PROOF_KEY")
if os.path.exists(PROOF_KEY_FILE):
    PROOF_KEY = open(PROOF_KEY_FILE).read().strip()
else:
    PROOF_KEY = secrets.token_hex(32)
    with open(PROOF_KEY_FILE, "w") as f:
        f.write(PROOF_KEY)
    os.chmod(PROOF_KEY_FILE, 0o600)

# Two listeners, on purpose.
#
# PHONE_PORT is what the Cloudflare tunnel points at and carries only
# phone-facing endpoints. HOST_PORT is bound to 127.0.0.1 and carries the
# powerful host endpoints (/exec, /cmd, /paircode).
#
# They must not be the same port: cloudflared runs on this machine and
# connects to the origin from 127.0.0.1, so a request arriving through
# the tunnel is indistinguishable from a local one by peer address.
# Separating the ports makes the host API physically unreachable from the
# tunnel, no matter what credential an attacker holds.
PHONE_PORT = int(os.environ.get("BRIDGE_PORT", "8770"))
HOST_PORT = int(os.environ.get("BRIDGE_HOST_PORT", "8771"))
# How long a phone waits for work before the poll returns empty.
#
# This has to be longer than ACK_TIMEOUT, so that a phone which is
# already waiting picks up a command that was taken back from another
# phone that never acknowledged it.
POLL_HOLD = 40.0
MAX_UPLOAD = 96 * 1024 * 1024

SESSION_FILE = os.path.join(BASE, "sessions.json")
PAIR_FILE = os.path.join(BASE, "paircodes.json")
SESSION_TTL = 30 * 24 * 3600
PAIR_TTL = 3600.0
PAIR_MAX_ATTEMPTS = 12

_cv = threading.Condition()
_queue = []
_results = {}
_history = []

# Every live poll thread registers here, keyed by its session. A newer
# poll with the same key supersedes the older one, so a thread left
# behind by a dying agent can never swallow a command.
_poll_gen = {}
_pollers = {}

# Commands handed to a poll thread but not yet confirmed delivered.
_reserved = {}

# Commands written to a phone but not yet acknowledged by it. A command
# stays here until the phone confirms it has the command, so a write
# into a socket whose peer is already gone can never swallow it.
_pending_ack = {}

# Command ids that were handed to one phone and then taken back because
# that phone never acknowledged them. A phone that restarts uses this
# list to know which in-flight commands were given away and must not be
# resumed.
_revoked = []

# Command ids that a phone acknowledged and that are still waiting for
# their result. A phone that was interrupted in the middle of a command
# may only resume a command the bridge is still waiting for.
_acked = []

# How long a reservation may block the queue before it is considered stale.
RESERVE_TTL = 45.0

# How long a delivered command may sit unacknowledged before the server
# hands it to another phone. A phone that received the command but died
# before acknowledging it never ran it, so giving it to somebody else
# cannot double-execute anything.
#
# This has to be comfortably longer than the time a phone needs to
# acknowledge, including its retries over a slow link.
ACK_TIMEOUT = 30.0

# Reentrant: the helpers below take this lock and then call save_*
# helpers that take it again. A plain Lock would deadlock the first time
# a pairing code was minted, which would break pairing entirely.
_state_lock = threading.RLock()
_sessions = {}   # token -> {"created": ts, "label": str, "client": str}
_pair_codes = {}  # code -> {"expires": ts, "attempts": int}

# The current session per phone, and the sessions that were replaced by a
# re-pair. A replaced session is rejected so an old agent cannot compete
# with the new one for commands.
_client_sessions = {}
_superseded = set()


def _read(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def _write_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def load_state():
    global _sessions, _pair_codes, _client_sessions
    with _state_lock:
        try:
            with open(SESSION_FILE) as f:
                _sessions = json.load(f)
        except Exception:
            _sessions = {}
        try:
            with open(PAIR_FILE) as f:
                _pair_codes = json.load(f)
        except Exception:
            _pair_codes = {}
        # Rebuild the client -> current session map from the sessions.
        _client_sessions = {}
        for tok, rec in _sessions.items():
            client = rec.get("client")
            if client:
                _client_sessions[client] = tok


def save_sessions():
    with _state_lock:
        _write_json(SESSION_FILE, _sessions)


def save_pair_codes():
    with _state_lock:
        _write_json(PAIR_FILE, _pair_codes)


load_state()


def discovery_topic():
    return _read(os.path.join(BASE, "NTFY_TOPIC"))


def tunnel_url():
    return _read(os.path.join(BASE, "TUNNEL_URL"))


def server_proof():
    """
    A value only this server can produce.

    The phone knows the expected proof, so it can tell a real bridge
    endpoint from a hostile one that merely published itself to the
    discovery topic.

    The proof is keyed by a dedicated server-identity key rather than by
    the master token, so rotating the master token does not invalidate
    proofs that phones already hold. It is bound to the discovery topic,
    which is what makes a proof from one topic useless against another.
    """
    msg = ("arena-bridge-v1|" + discovery_topic()).encode()
    return hmac.new(PROOF_KEY.encode(), msg, hashlib.sha256).hexdigest()


def doh_helpers():
    """The DNS-over-HTTPS fallback helpers, inlined into served scripts."""
    try:
        with open(os.path.join(BASE, "doh_resolve.sh")) as f:
            return f.read()
    except OSError:
        return ""


def agent_script():
    with open(os.path.join(BASE, "agent.sh")) as f:
        body = f.read()
    return (
        body.replace("__BRIDGE_URL__", tunnel_url())
        .replace("__DISCOVERY_TOPIC__", discovery_topic())
        .replace("__BRIDGE_PROOF__", server_proof())
        .replace("__DOH_HELPERS__", doh_helpers())
    )


def bootstrap_script(pair_code=""):
    """
    The script the phone runs before it has a session.

    It carries the discovery topic (so the phone can keep finding the
    bridge after a tunnel restart) but no long-lived secret. The pairing
    code is single-use and short-lived, and it was already required to
    fetch this script, so handing it back here changes nothing. The
    session token itself only ever travels over the pairing call.
    """
    with open(os.path.join(BASE, "phone_setup.sh")) as f:
        body = f.read()
    return (
        body.replace("__BRIDGE_URL__", tunnel_url())
        .replace("__DISCOVERY_TOPIC__", discovery_topic())
        .replace("__PAIR_CODE__", pair_code)
        .replace("__DOH_HELPERS__", doh_helpers())
    )


# --------------------------------------------------------------------------
# pairing codes
# --------------------------------------------------------------------------

def mint_pair_code(label=""):
    now = time.time()
    with _state_lock:
        for code, rec in list(_pair_codes.items()):
            if rec.get("expires", 0) < now:
                _pair_codes.pop(code, None)
        code = secrets.token_hex(4).upper()
        _pair_codes[code] = {"expires": now + PAIR_TTL, "attempts": 0, "label": label}
        save_pair_codes()
    return code, now + PAIR_TTL


def check_pair_code(code):
    """True if the code is live and has attempts left. Does not consume it."""
    now = time.time()
    with _state_lock:
        rec = _pair_codes.get(code)
        if not rec:
            return False
        if rec.get("expires", 0) < now:
            _pair_codes.pop(code, None)
            save_pair_codes()
            return False
        if rec.get("attempts", 0) >= PAIR_MAX_ATTEMPTS:
            return False
        rec["attempts"] = rec.get("attempts", 0) + 1
        save_pair_codes()
        return True


def consume_pair_code(code):
    with _state_lock:
        if code in _pair_codes:
            _pair_codes.pop(code, None)
            save_pair_codes()


# --------------------------------------------------------------------------
# sessions
# --------------------------------------------------------------------------

def issue_session(label="", client=""):
    token = secrets.token_hex(32)
    with _state_lock:
        now = time.time()
        for tok, rec in list(_sessions.items()):
            if now - rec.get("created", 0) > SESSION_TTL:
                _sessions.pop(tok, None)
        _sessions[token] = {"created": now, "label": label[:64], "client": client[:64]}
        # A phone that re-pairs replaces its old session. Remember the old
        # one so a stale agent still running with it is told to stop,
        # instead of racing the new agent for commands.
        if client:
            previous = _client_sessions.get(client)
            if previous and previous != token:
                _superseded.add(previous)
                stale = previous
            else:
                stale = None
            _client_sessions[client] = token
        else:
            stale = None
        save_sessions()
    if stale:
        # Wake any poll thread parked on the replaced session so it stops
        # competing with the newly paired agent for commands.
        supersede_session(stale)
    return token


def session_valid(token):
    if not token:
        return False
    with _state_lock:
        if token in _superseded:
            return False
        rec = _sessions.get(token)
        if not rec:
            return False
        if time.time() - rec.get("created", 0) > SESSION_TTL:
            _sessions.pop(token, None)
            save_sessions()
            return False
        return True


def revoke_sessions():
    """Invalidate every session and wake any poll thread parked on one."""
    with _state_lock:
        tokens = list(_sessions.keys())
        _sessions.clear()
        _client_sessions.clear()
        save_sessions()
    with _cv:
        for token in tokens:
            _poll_gen[token] = _poll_gen.get(token, 0) + 1
        _cv.notify_all()


def revoke_matching(match):
    """Invalidate only one phone's sessions, leaving the others paired.

    ``match`` may be a phone's label/client id, or the last 8 characters
    of its session token (the token_tail shown by /sessions). A phone
    that re-paired may hold more than one session under the same label;
    all of them are revoked. Returns a list of {label, token_tail} for
    the sessions that were revoked.
    """
    match = str(match or "").strip()
    if not match:
        return []
    with _state_lock:
        tokens = [
            tok for tok, rec in list(_sessions.items())
            if match in (rec.get("label", ""), rec.get("client", ""))
            or tok.endswith(match)
        ]
        revoked = []
        for tok in tokens:
            rec = _sessions.pop(tok, {})
            _superseded.add(tok)
            revoked.append({"label": rec.get("label", ""), "token_tail": tok[-8:]})
            for client, cur in list(_client_sessions.items()):
                if cur == tok:
                    del _client_sessions[client]
        if tokens:
            save_sessions()
    with _cv:
        for tok in tokens:
            _poll_gen[tok] = _poll_gen.get(tok, 0) + 1
        if tokens:
            _cv.notify_all()
    return revoked


def supersede_session(token):
    """Retire one session and wake any poll thread parked on it."""
    with _state_lock:
        _superseded.add(token)
    with _cv:
        _poll_gen[token] = _poll_gen.get(token, 0) + 1
        _cv.notify_all()


# --------------------------------------------------------------------------
# command queue
# --------------------------------------------------------------------------

def enqueue(cmd):
    with _cv:
        _queue.append(cmd)
        _cv.notify_all()
    return cmd["id"]


def poll(timeout=POLL_HOLD, client="", session="", instance="", alive=None):
    """
    Wait for the next command.

    The command stays RESERVED, not consumed, until the response has
    actually been written. A phone whose connection dropped leaves a poll
    thread parked here; writing into a socket nobody reads loses the
    command, so the caller commits or releases it explicitly.

    Supersession is keyed on the SESSION token. When an agent restarts
    and polls again with the same session, the new poll bumps that
    session's generation, and any older poll thread for the same session
    wakes up, sees it is stale and abandons its wait instead of taking
    the command. A stale thread that claimed the command would write it
    into a socket nobody is reading, and the command would be lost.
    """
    key = session or client or instance
    deadline = time.time() + timeout
    with _cv:
        gen = _poll_gen.get(key, 0) + 1
        _poll_gen[key] = gen
        _cv.notify_all()
        try:
            while True:
                # A newer poll with the same session supersedes this one.
                if _poll_gen.get(key, 0) != gen:
                    return None
                # The session may have been revoked or replaced while this
                # thread was parked. A revoked session must not be allowed
                # to claim a command: it would write the command into a
                # socket nobody is reading, and the command would be lost.
                if session and not session_valid(session):
                    return None
                if alive is not None and not alive():
                    return None
                if _queue:
                    cmd = _queue[0]
                    # Another poll thread may already be delivering this
                    # one. Wait for it rather than handing out a duplicate.
                    reserved_at = _reserved.get(cmd["id"])
                    if reserved_at is None or time.time() - reserved_at > RESERVE_TTL:
                        _reserved[cmd["id"]] = time.time()
                        return cmd
                left = deadline - time.time()
                if left <= 0:
                    return None
                _cv.wait(min(left, 0.25))
        finally:
            with _cv:
                _pollers.pop(key, None)


def commit(cmd):
    """The command was delivered; drop it from the queue."""
    with _cv:
        _reserved.pop(cmd["id"], None)
        _pending_ack.pop(cmd["id"], None)
        if _queue and _queue[0]["id"] == cmd["id"]:
            _queue.pop(0)
        _cv.notify_all()


def release(cmd):
    """The command could not be delivered; put it back for the next agent."""
    with _cv:
        _reserved.pop(cmd["id"], None)
        _pending_ack.pop(cmd["id"], None)
        if not any(c["id"] == cmd["id"] for c in _queue):
            _queue.insert(0, cmd)
        _cv.notify_all()


def ack(cmd_id):
    """
    The phone confirms it has the command. Only now does the command
    leave the queue.

    Writing a command into a socket is not proof that it arrived: the
    kernel accepts the bytes even when the phone is already gone, and
    the command is then lost forever. The phone acknowledges the
    command the moment it receives it, so a command that was never
    acknowledged is handed back to the queue and retried.

    Only the delivery that is still outstanding is acknowledged. If the
    command was already taken back and handed to another phone, a late
    acknowledgement must not pull it out of that phone's hands, or both
    would run it.
    """
    with _cv:
        if cmd_id not in _pending_ack:
            _reserved.pop(cmd_id, None)
            return False
        cmd = None
        for c in _queue:
            if c["id"] == cmd_id:
                cmd = c
                break
        if cmd is None:
            _pending_ack.pop(cmd_id, None)
            _reserved.pop(cmd_id, None)
            return False
        _pending_ack.pop(cmd_id, None)
        _reserved.pop(cmd_id, None)
        _queue.remove(cmd)
        # Remember that this phone owns the command until its result
        # arrives, so a phone that was interrupted can be told it may
        # finish the command.
        _acked.append(cmd_id)
        del _acked[:-200]
        _cv.notify_all()
        return True


def revoked_ids():
    """Command ids that were taken back from a phone that never acked."""
    with _cv:
        return list(_revoked)


def claim_for_resume(cmd_id):
    """
    A phone is restarting and found an interrupted command.

    Tell the phone whether it still owns that command, so a command
    that was already given to another phone is not run twice.

    Returns (owned, state).
    """
    with _cv:
        if cmd_id in _revoked:
            return False, "revoked"
        if cmd_id in _results:
            return False, "done"
        if cmd_id in _queue:
            # The command never made it out of the queue, so this
            # phone still owns it. Acknowledge it now so the watchdog
            # does not hand it to somebody else while the phone
            # re-runs it.
            for c in _queue:
                if c["id"] == cmd_id:
                    _pending_ack[cmd_id] = time.time()
                    break
            _cv.notify_all()
            return True, "ours"
        if cmd_id in _acked:
            # The command left the queue after an acknowledgement, so
            # the bridge is still waiting for its result.
            return True, "ours"
        # The bridge has never heard of this command, so there is
        # nothing to resume.
        return False, "unknown"


def trace(what):
    """Append a line to the diagnostic trace, if tracing is enabled."""
    if os.environ.get("BRIDGE_TRACE"):
        try:
            with open(os.path.join(BASE, "server-trace.log"), "a") as f:
                f.write(f"{time.time():.3f} {what}\n")
        except OSError:
            pass


def _ack_watchdog():
    """
    Return commands that were written but never acknowledged.

    A phone that received the command but died before acknowledging it
    never ran it, so giving it to somebody else cannot double-execute
    anything. The id is remembered as revoked so that phone, if it
    comes back, does not resume the command that was given away.
    """
    while True:
        try:
            _ack_sweep()
        except Exception as e:  # never let the watchdog die
            trace(f"ack watchdog error: {e!r}")
        time.sleep(1.0)


def _ack_sweep():
    now = time.time()
    expired = []
    with _cv:
        for cmd_id, sent_at in list(_pending_ack.items()):
            if now - sent_at > ACK_TIMEOUT:
                expired.append(cmd_id)
    for cmd_id in expired:
        with _cv:
            cmd = None
            for c in _queue:
                if c["id"] == cmd_id:
                    cmd = c
                    break
            if cmd is None:
                _pending_ack.pop(cmd_id, None)
                continue
            _pending_ack.pop(cmd_id, None)
            _reserved.pop(cmd_id, None)
            _queue.remove(cmd)
            # Put it back at the front so the next phone to poll picks
            # it up immediately.
            _queue.insert(0, cmd)
            _revoked.append(cmd_id)
            # Keep the list free of duplicates so a phone does not see
            # the same id twice.
            seen = set()
            _revoked[:] = [i for i in reversed(_revoked)
                           if not (i in seen or seen.add(i))]
            del _revoked[:-100]
            _cv.notify_all()
        trace(f"no ack within {ACK_TIMEOUT:.0f}s, re-queueing id={cmd_id}")


def put_result(res):
    with _cv:
        _results[res.get("id")] = res
        _history.append({"id": res.get("id"), "ok": res.get("ok"), "ts": time.time()})
        del _history[:-50]
        rid = res.get("id")
        if rid in _acked:
            _acked.remove(rid)
        _cv.notify_all()


def take_result(cmd_id, timeout=240.0):
    deadline = time.time() + timeout
    with _cv:
        while cmd_id not in _results:
            left = deadline - time.time()
            if left <= 0:
                return None
            _cv.wait(left)
        return _results.pop(cmd_id)


class Handler(BaseHTTPRequestHandler):
    """
    Phone-facing endpoints.

    This handler is served on PHONE_PORT, which is the only port the
    Cloudflare tunnel exposes. It can talk to the phone and pair a phone,
    and that is all. It cannot run commands: enqueueing work for the
    phone is the host's privilege, and the host's API is on a separate
    loopback port that the tunnel cannot reach.
    """

    protocol_version = "HTTP/1.1"
    role = "phone"

    def log_message(self, *a):
        pass

    def handle_one_request(self):
        # Each request on a keep-alive connection starts with an unread
        # body state.
        self._body_done = False
        return BaseHTTPRequestHandler.handle_one_request(self)

    def _trace(self, what):
        trace(what)

    def _peer_alive(self):
        """False once the phone has hung up on us."""
        conn = self.connection
        if conn is None:
            return False
        try:
            # Peek at the socket: an empty read means the peer closed it.
            data = conn.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT)
            if data == b"":
                return False
            return True
        except BlockingIOError:
            # No data pending, but the connection is still open.
            return True
        except OSError:
            return False
        except Exception:
            return True

    def _send(self, code, body=b"", ctype="application/json"):
        # Always drain the request body before replying.
        #
        # HTTP/1.1 keep-alive means the next request may arrive on this
        # same socket. If we answer without reading the body, the leftover
        # bytes are parsed as the start of the NEXT request line, and the
        # server answers it with "Unsupported method ('{}GET')". Cloudflare
        # reuses one origin connection for many requests, so one
        # unanswered body breaks every request that follows it.
        self._drain_body()
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _drain_body(self):
        """Read and discard any unread request body."""
        if getattr(self, "_body_done", False):
            return
        self._body_done = True
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            length = 0
        if length <= 0:
            return
        remaining = min(length, MAX_UPLOAD)
        try:
            while remaining > 0:
                chunk = self.rfile.read(min(remaining, 65536))
                if not chunk:
                    break
                remaining -= len(chunk)
        except Exception:
            pass

    def _json(self, code, obj):
        self._send(code, json.dumps(obj))

    def _master_ok(self):
        return secrets.compare_digest(self.headers.get("X-Bridge-Token", ""), TOKEN)

    def _loopback(self):
        """True when the request came from this machine."""
        host = self.client_address[0] if self.client_address else ""
        return host in ("127.0.0.1", "::1", "localhost")

    def _host_ok(self):
        """
        Host-side authority: the master token AND a loopback peer.

        The tunnel exposes every path, so without the loopback check a
        stolen master token could drive the queue from anywhere. The host
        CLI talks to 127.0.0.1, so nothing legitimate is lost.
        """
        return self._master_ok() and self._loopback()

    def _session_ok(self):
        return session_valid(self.headers.get("X-Bridge-Session", ""))

    def _phone_ok(self):
        """
        Phone-side authority: a session token only.

        The master token is deliberately NOT accepted here, so a leaked
        master token can never be used to poll for or post commands.
        """
        return self._session_ok()

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            self._body_done = True
            return {}
        if n > MAX_UPLOAD:
            self._body_done = True
            return None
        raw = self.rfile.read(n)
        self._body_done = True
        try:
            return json.loads(raw.decode("utf-8", "replace"))
        except Exception:
            return None

    def do_GET(self):
        path = self.path.split("?")[0]
        query = self.path.split("?")[1] if "?" in self.path else ""
        q = {}
        for pair in query.split("&"):
            if "=" in pair:
                k, v = pair.split("=", 1)
                q[k] = v

        # ---- public endpoints -------------------------------------------
        if path == "/health":
            with _cv:
                depth = len(_queue)
            return self._json(
                200,
                {
                    "ok": True,
                    "queue": depth,
                    "proof": server_proof(),
                    "sessions": len(_sessions),
                },
            )

        if path == "/bootstrap.sh":
            # The bootstrap is handed out only to someone who already holds
            # a live pairing code, so the discovery topic is not leaked to
            # random scanners of the tunnel.
            code = q.get("c", "")
            if not check_pair_code(code):
                return self._send(403, "pairing code required")
            return self._send(200, bootstrap_script(code), "text/x-shellscript")

        # ---- phone endpoints --------------------------------------------
        if path == "/agent.sh":
            if not self._phone_ok():
                return self._send(403, "session required")
            return self._send(200, agent_script(), "text/x-shellscript")

        if path == "/termux-setup.sh":
            # Termux configuration installer for a freshly paired phone.
            # Session required, same as the agent; the script carries no
            # credential of its own.
            if not self._phone_ok():
                return self._send(403, "session required")
            try:
                with open(os.path.join(BASE, "termux-setup.sh")) as f:
                    body = f.read()
            except OSError:
                return self._send(404, "no termux setup script")
            return self._send(200, body, "text/x-shellscript")

        if path == "/termux.properties":
            # A user-supplied Termux properties file (verbatim), served
            # to a paired phone so it can install it as
            # ~/.termux/termux.properties. Session required; the file
            # carries no credential.
            if not self._phone_ok():
                return self._send(403, "session required")
            try:
                with open(os.path.join(BASE, "termux-user.properties")) as f:
                    body = f.read()
            except OSError:
                return self._send(404, "no termux properties file")
            return self._send(200, body, "text/plain; charset=utf-8")

        if path == "/poll":
            if not self._phone_ok():
                return self._send(403, "session required")
            client = self.headers.get("X-Bridge-Client", "")[:64]
            instance = self.headers.get("X-Bridge-Instance", "")[:64]
            session = self.headers.get("X-Bridge-Session", "")[:64]
            cmd = poll(client=client, session=session, instance=instance,
                       alive=self._peer_alive)
            if cmd is None:
                self._trace(f"poll -> empty (client={client})")
                return self._json(200, {"id": None, "revoked": revoked_ids()})
            cmd["url"] = tunnel_url()
            cmd["revoked"] = revoked_ids()
            self._trace(f"poll -> {cmd['type']} {cmd['args'][:60]!r} id={cmd['id']}")
            # The command stays reserved until the phone acknowledges
            # it. A write into a socket is not proof of delivery: the
            # kernel accepts bytes even when the phone is already gone.
            with _cv:
                _pending_ack[cmd["id"]] = time.time()
            try:
                self._json(200, cmd)
            except (BrokenPipeError, ConnectionResetError, OSError):
                # The phone vanished between the poll and the write. Give
                # the command back so the next agent picks it up.
                self._trace(f"poll write failed, releasing id={cmd['id']}")
                release(cmd)
                return
            if not self._peer_alive():
                # The write went into a socket whose peer is gone, so the
                # command never reached a live agent. Hand it back.
                # The agent skips commands it has already run, so a
                # re-delivered command cannot run twice on the device.
                self._trace(f"peer gone after write, releasing id={cmd['id']}")
                release(cmd)
                return

        # ---- host endpoints ---------------------------------------------
        # These live on the separate loopback port. If a request for one
        # somehow lands here, refuse it rather than serve it.
        if path in ("/queue", "/sessions", "/exec", "/cmd", "/paircode",
                    "/revoke", "/clear"):
            return self._send(404, "nope")

        return self._send(404, "nope")

    def do_POST(self):
        path = self.path.split("?")[0]

        # ---- pairing ------------------------------------------------------
        if path == "/pair":
            body = self._body()
            if body is None:
                return self._send(400, "bad body")
            code = str(body.get("code", "")).strip().upper()
            if not check_pair_code(code):
                return self._json(403, {"ok": False, "error": "pairing code rejected"})
            consume_pair_code(code)
            token = issue_session(str(body.get("label", "")), str(body.get("client", "")))
            self._trace(f"paired label={body.get('label','')!r} tail={token[-8:]}")
            return self._json(200, {"ok": True, "session": token})

        # ---- phone-facing -------------------------------------------------
        if path == "/resume":
            if not self._phone_ok():
                return self._send(403, "session required")
            body = self._body()
            if body is None:
                return self._send(400, "bad body")
            owned, state = claim_for_resume(str(body.get("id", "")))
            self._trace(f"resume id={body.get('id')} state={state}")
            return self._json(200, {"ok": owned, "state": state})

        if path == "/ack":
            if not self._phone_ok():
                return self._send(403, "session required")
            body = self._body()
            if body is None:
                return self._send(400, "bad body")
            cmd_id = str(body.get("id", ""))
            ok = ack(cmd_id)
            self._trace(f"ack id={cmd_id} ok={ok}")
            return self._json(200, {"ok": ok})

        if path == "/result":
            if not self._phone_ok():
                return self._send(403, "session required")
            body = self._body()
            if body is None:
                return self._send(400, "bad body")
            self._trace(f"result id={body.get('id')} bytes={len(body.get('stdout',''))}")
            put_result(body)
            return self._json(200, {"ok": True})

        # Host commands are not served here. See the note on the class.
        return self._send(404, "nope")


class HostHandler(Handler):
    """
    Host-facing endpoints.

    Served on HOST_PORT, bound to 127.0.0.1 only. These are the powerful
    operations: queueing commands for the phone, minting pairing codes and
    revoking sessions. The Cloudflare tunnel never points at this port.
    """

    role = "host"

    def do_GET(self):
        path = self.path.split("?")[0]
        query = self.path.split("?")[1] if "?" in self.path else ""
        q = {}
        for pair in query.split("&"):
            if "=" in pair:
                k, v = pair.split("=", 1)
                q[k] = v

        if not self._master_ok():
            return self._send(403, "master token required")

        if path == "/queue":
            with _cv:
                pending = len(_queue)
            return self._json(
                200,
                {
                    "pending": pending,
                    "ids": [c["id"] for c in _queue],
                    "history": _history[-10:],
                    "tunnel": tunnel_url(),
                },
            )

        if path == "/sessions":
            with _state_lock:
                listing = [
                    {
                        "created": rec.get("created"),
                        "label": rec.get("label"),
                        "token_tail": tok[-8:],
                    }
                    for tok, rec in _sessions.items()
                ]
            return self._json(200, {"sessions": listing})

        if path == "/result":
            qid = q.get("id", "")
            with _cv:
                res = _results.get(qid)
            if res is None:
                return self._json(202, {"id": qid, "pending": True})
            return self._json(200, res)

        return self._send(404, "nope")

    def do_POST(self):
        path = self.path.split("?")[0]

        if not self._master_ok():
            return self._send(403, "master token required")

        if path == "/clear":
            # Throw away every command that has not been handed to a
            # phone yet. Useful when commands pile up while no phone
            # is connected.
            body = self._body() or {}
            wanted = set(body.get("ids") or [])
            with _cv:
                if wanted:
                    dropped = [c["id"] for c in _queue if c["id"] in wanted]
                    _queue[:] = [c for c in _queue if c["id"] not in wanted]
                else:
                    dropped = [c["id"] for c in _queue]
                    _queue.clear()
                for cid in dropped:
                    _pending_ack.pop(cid, None)
                    _reserved.pop(cid, None)
                _cv.notify_all()
            self._trace(f"cleared {len(dropped)} queued commands")
            return self._json(200, {"ok": True, "cleared": dropped})

        if path == "/paircode":
            body = self._body() or {}
            code, expires = mint_pair_code(str(body.get("label", "")))
            return self._json(200, {"ok": True, "code": code, "expires": expires})

        if path == "/revoke":
            body = self._body() or {}
            target = str(
                body.get("target") or body.get("label") or body.get("client")
                or body.get("token_tail") or ""
            ).strip()
            if target:
                revoked = revoke_matching(target)
                return self._json(200, {"ok": True, "target": target, "revoked": revoked})
            revoke_sessions()
            return self._json(200, {"ok": True, "revoked": True})

        if path in ("/cmd", "/exec"):
            body = self._body()
            if body is None:
                return self._send(400, "bad body")
            cmd = {
                "id": body.get("id") or secrets.token_hex(8),
                "type": body.get("type", "shell"),
                "args": body.get("args", ""),
                "ts": time.time(),
            }
            enqueue(cmd)
            self._trace(f"exec {path} {cmd['type']} {cmd['args'][:60]!r} id={cmd['id']}")
            if path == "/cmd":
                return self._json(200, {"id": cmd["id"]})
            res = take_result(cmd["id"], timeout=240.0)
            if res is None:
                return self._json(504, {"id": cmd["id"], "error": "timeout waiting for phone"})
            return self._json(200, res)

        return self._send(404, "nope")


def serve(port, handler, host="0.0.0.0"):
    srv = ThreadingHTTPServer((host, port), handler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


if __name__ == "__main__":
    threading.Thread(target=_ack_watchdog, daemon=True).start()
    serve(PHONE_PORT, Handler, "0.0.0.0")
    serve(HOST_PORT, HostHandler, "127.0.0.1")
    print(
        f"bridge listening on 0.0.0.0:{PHONE_PORT} (phone) "
        f"and 127.0.0.1:{HOST_PORT} (host)",
        flush=True,
    )
    while True:
        time.sleep(3600)
