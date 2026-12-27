#!/usr/bin/env python3
"""
Render the phone's pairing command as a QR code PNG.

The QR holds a SHORT command: it fetches the real command from a
private, randomly named ntfy topic and runs it. A QR code has to stay
small to be scanned reliably from a phone screen, and the full command
is long (it finds the live bridge address, falls back to DNS-over-HTTPS
and reports every step as it goes).

    pair_qr.py <pairing-code>

It prints two things:

  * the full command, to be pasted into Termux by hand
  * the short command, which is what the QR code contains

The private topic name is 128 bits of randomness, so it cannot be
guessed. Only somebody holding the QR can read the pairing code it
carries. The code is single-use and expires after an hour.
"""
import os
import secrets
import sys
import urllib.error
import urllib.request

BASE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(BASE, "shots", "pair-qr.png")
PAIR_TOPIC_FILE = os.path.join(BASE, "PAIR_TOPIC")


def read(name):
    try:
        with open(os.path.join(BASE, name)) as f:
            return f.read().strip()
    except OSError:
        return ""


def full_command(code):
    """The long command, with every step reported as it happens."""
    topic = read("NTFY_TOPIC")
    return (
        "T="
        f"{topic}; C={code}; "
        "echo '[arena] looking for the bridge...'; "
        "ok=0; "
        "for pass in 1 2 3 4 5 6; do "
        "[ \"$ok\" != \"0\" ] && break; "
        "if [ \"$pass\" -gt 1 ]; then echo \"[arena] the bridge is unreachable "
        "right now, retrying (attempt $pass of 6)...\"; sleep 10; fi; "
        "for u in $(curl -fsSL --max-time 20 \"https://ntfy.sh/$T/raw?poll=1&since=24h\" "
        "| grep -oE 'U=https://[^ ]+' | tac | awk '!seen[$0]++'); do u=${u#U=}; "
        "h=${u#https://}; h=${h%%/*}; "
        "ip=$(curl -fsS -m 10 -H 'accept: application/dns-json' "
        "\"https://cloudflare-dns.com/dns-query?name=$h&type=A\" "
        "| grep -oE '[0-9]{1,3}(\\.[0-9]{1,3}){3}' | head -1); "
        "r=\"\"; [ -n \"$ip\" ] && r=\"--resolve $h:443:$ip\"; "
        "echo \"[arena] trying $u\"; "
        # $HOME, not /tmp: Termux/Android has no /tmp directory.
        "code=$(curl -s $r -m 20 -o $HOME/.arena-bootstrap.sh -w '%{http_code}' "
        "\"$u/bootstrap.sh?c=$C\"); "
        "if [ \"$code\" = \"200\" ]; then "
        "echo '[arena] running the setup...'; ok=1; "
        "sh $HOME/.arena-bootstrap.sh; break; "
        "elif [ \"$code\" = \"403\" ]; then ok=2; "
        "echo '[arena] that pairing code was refused: it is single-use and expires after an hour.'; "
        "echo '[arena] on the host run:  ./bridge.sh phone   and use the new command.'; "
        "break; "
        "else echo \"[arena] $u answered $code\"; fi; done; done; "
        "[ \"$ok\" = \"0\" ] && echo '[arena] no working bridge was found. Check the phone has internet, then ask for a new command.'; "
        "echo '[arena] done.'"
    )


def pair_topic():
    """A private topic name, reused so the QR stays stable."""
    topic = read("PAIR_TOPIC")
    if not topic:
        topic = "arena-pair-" + secrets.token_hex(16)
        with open(PAIR_TOPIC_FILE, "w") as f:
            f.write(topic)
        os.chmod(PAIR_TOPIC_FILE, 0o600)
    return topic


def code_is_live(code):
    """
    Is this pairing code still usable?

    The private topic must only ever carry a command the phone can
    actually run. A dead code published there would make the QR fetch
    a command that is guaranteed to be refused.
    """
    import json
    import time

    try:
        with open(os.path.join(BASE, "paircodes.json")) as f:
            codes = json.load(f)
    except Exception:
        return True  # cannot tell, assume it is fine
    rec = codes.get(code) or codes.get(code.upper())
    if not rec:
        return False
    try:
        return float(rec.get("expires", 0)) > time.time()
    except Exception:
        return True


def publish_command(topic, command):
    """Put the command in the private topic."""
    last = ""
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(
                f"https://ntfy.sh/{topic}",
                data=command.encode(),
                headers={"Content-Type": "text/plain; charset=utf-8"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=30) as r:
                if r.status == 200:
                    return True
                last = f"HTTP {r.status}"
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}"
        except Exception as e:
            last = str(e)
        import time

        time.sleep(4)
    print(f"(could not publish the command: {last})", file=sys.stderr)
    return False


def short_command(topic):
    """
    What the QR code holds: fetch the real command and run it.

    The fetch is checked before the result is handed to the shell.
    An unknown topic answers HTTP 200 with an empty body, and a
    mistyped topic answers with an HTML error page. Running either of
    those produces a baffling shell syntax error, so they are caught
    and reported plainly instead.
    """
    return (
        "c=$(curl -fsSL --max-time 30 'https://ntfy.sh/"
        f"{topic}/raw?poll=1&since=24h' | tail -1); "
        "case \"$c\" in "
        "T=arena-bridge-*) sh -c \"$c\" ;; "
        "*) echo '[arena] could not fetch the setup command.'; "
        "echo '[arena] ask the host for a fresh one:  ./bridge.sh phone' ;; "
        "esac"
    )


def main():
    if len(sys.argv) < 2:
        print("usage: pair_qr.py <pairing-code>", file=sys.stderr)
        return 1
    code = sys.argv[1].strip()

    topic = pair_topic()
    command = full_command(code)
    published = False
    if code_is_live(code):
        published = publish_command(topic, command)
    else:
        print(
            f"  (the pairing code {code} has already been used or has "
            "expired, so it was not published)",
            file=sys.stderr,
        )
    short = short_command(topic)

    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    if published:
        # The QR carries the short form, which is small enough to scan
        # reliably from a phone screen.
        qr_text = short
    else:
        # Without the private topic the QR has to carry the whole
        # command, which is a poor QR but better than nothing.
        qr_text = command

    try:
        import segno

        segno.make(qr_text, error="l").save(
            OUT, scale=8, border=4, dark="#000000", light="#ffffff"
        )
    except Exception:
        try:
            import qrcode

            qrcode.make(qr_text).save(OUT)
        except Exception as e:
            print(f"(no QR encoder available: {e})", file=sys.stderr)
            return 0

    print(f"  Full command to paste into Termux:\n    {command}")
    if published:
        print(f"\n  QR code holds this shorter command:\n    {short}")
    print(f"\n  QR code: {OUT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
