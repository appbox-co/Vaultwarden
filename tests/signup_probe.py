"""
Asks a container for a sign-up from outside, over and over, from its first
start until stopped. tests/smoke.sh runs it on the Docker host against the
container's own address, which is what the Appbox proxy connects to.

Usage: signup_probe.py <container> <log> <stop-file>

The log ends with one line per answer seen, with how often it was seen:
  closed   nothing listens on the address
  open     a sign-up was accepted
  refused  Vaultwarden answered and refused the sign-up
  limited  Vaultwarden answered 429: it allows ten requests a minute after each
           start. Its sign-up setting is read at start, so the first ten decide.
"""

import http.client
import json
import os
import subprocess
import sys
import time
from collections import Counter

container, log, stop_file = sys.argv[1:]


def address():
    """The container's address, or "" while it is not running."""
    out = subprocess.run(
        ["docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", container],
        capture_output=True, text=True)
    ip = out.stdout.strip()
    return "" if ip == "invalid IP" else ip


def sign_up(ip):
    conn = http.client.HTTPConnection(ip, 80, timeout=2)
    try:
        conn.request("POST", "/identity/accounts/register/send-verification-email",
                     json.dumps({"email": "intruder@example.test", "name": "x"}),
                     {"Content-Type": "application/json"})
        status = conn.getresponse().status
        return "open" if status < 300 else "limited" if status == 429 else "refused"
    except OSError:
        return "closed"
    finally:
        conn.close()


seen = Counter()
ip = ""
while not os.path.exists(stop_file):
    ip = ip or address()
    answer = sign_up(ip) if ip else "closed"
    seen[answer] += 1
    if answer == "closed":
        ip = ""
    time.sleep(0.2 if answer == "limited" else 0.02)

with open(log, "w") as f:
    for answer, count in sorted(seen.items()):
        f.write(f"{answer} {count}\n")
