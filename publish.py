#!/usr/bin/env python3
"""
Publish the bridge's current endpoint to the ntfy discovery topic.

The ntfy topic is the phone's permanent address book: the topic URL never
changes, while the Cloudflare tunnel hostname behind it does. Each publish
adds ONE line to the topic, and the newest line is always the current
endpoint. The phone re-reads the topic whenever its connection breaks, so a
tunnel restart heals itself with no action on the phone.

WHAT IS PUBLISHED
-----------------
Only the endpoint URLs, one per tunnel (the supervisor runs an
HTTP/2 and a QUIC tunnel side by side, because a single quick tunnel
has a single edge connection and one drop is a total outage):

    U=https://something.trycloudflare.com
    U=https://something-else.trycloudflare.com

No token, no session credential, no pairing code. The topic is the least
trusted part of the system: anyone who can read it learns only a hostname.
A phone that reads the topic still has to hold a session token it obtained
through the pairing flow, and that token is never written here.

The phone additionally verifies the endpoint's "proof" (an HMAC the host
alone can compute) before switching, so a hostile endpoint published to the
topic cannot impersonate the real bridge.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

BASE = os.path.dirname(os.path.abspath(__file__))

# Republish the endpoint this long after the previous publish, so the
# topic never empties out under ntfy's message expiry.
REPUBLISH_AFTER = 30 * 60


def read(name):
    try:
        with open(os.path.join(BASE, name)) as f:
            return f.read().strip()
    except OSError:
        return ""


def topic_state(topic):
    """
    Return (latest_url, age_seconds_of_newest_message).

    The age matters: ntfy expires messages after roughly 12 hours, so a
    topic whose endpoint has not changed still needs periodic
    republication or it would go empty and the phone could not rediscover
    us after a tunnel restart.
    """
    latest = []
    newest = 0.0
    try:
        req = urllib.request.Request(f"https://ntfy.sh/{topic}/json?poll=1&since=24h")
        with urllib.request.urlopen(req, timeout=25) as r:
            raw = r.read().decode("utf-8", "replace")
    except Exception:
        return "", 0.0

    dec = json.JSONDecoder()
    i = 0
    while i < len(raw):
        while i < len(raw) and raw[i] in " \r\n\t":
            i += 1
        if i >= len(raw):
            break
        try:
            obj, i = dec.raw_decode(raw, i)
        except Exception:
            break
        if not isinstance(obj, dict) or obj.get("event") != "message":
            continue
        body = obj.get("message") or ""
        urls = re.findall(r"U=(https://\S+)", body)
        if urls:
            latest = urls
        ts = float(obj.get("time") or 0)
        if ts > newest:
            newest = ts
    age = time.time() - newest if newest else 1e9
    return latest, age


def main():
    topic = read("NTFY_TOPIC")
    # One URL per tunnel. TUNNEL_URL_QUIC only exists when the QUIC
    # supervisor instance is running.
    urls = []
    for name in ("TUNNEL_URL", "TUNNEL_URL_QUIC"):
        u = read(name)
        if u and u not in urls:
            urls.append(u)

    if not topic:
        print("no NTFY_TOPIC", file=sys.stderr)
        return 1
    if not urls:
        print("no TUNNEL_URL yet", file=sys.stderr)
        return 1

    # Do not re-publish an endpoint the topic already carries, but DO
    # republish when the newest message is old enough that ntfy may have
    # expired it. Otherwise a long-lived tunnel would let the topic go
    # empty and the phone would lose the ability to rediscover us.
    latest, age = topic_state(topic)
    if set(latest or []) == set(urls) and age < REPUBLISH_AFTER:
        print(f"topic already carries {' '.join(urls)}")
        return 0

    # The payload is the endpoints and nothing else. No credential of
    # any kind is written to the discovery topic.
    body = "\n".join(f"U={u}" for u in urls)

    if len(body) > 4000:
        print(f"publish body too long ({len(body)} bytes)", file=sys.stderr)
        return 1

    last_error = ""
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(
                f"https://ntfy.sh/{topic}",
                data=body.encode(),
                headers={"Content-Type": "text/plain; charset=utf-8"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=30) as r:
                status = r.status
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", "replace")[:160]
            last_error = f"HTTP {e.code} {detail}"
            status = e.code
        except Exception as e:
            last_error = str(e)
            status = 0

        if status == 200:
            # The phone re-reads the topic and health-checks the endpoint
            # itself before switching, so a just-published hostname that
            # has not propagated yet is fine here.
            print(f"published to https://ntfy.sh/{topic} ({len(body)} bytes)")
            return 0

        print(f"publish failed (try {attempt}): {last_error}")
        time.sleep(5)

    print(f"gave up publishing: {last_error}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
