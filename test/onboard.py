"""Onboard a fresh Home Assistant and print an access token (test only)."""

import json
import sys
import time
import urllib.parse
import urllib.request

base = sys.argv[1]
client_id = base + "/"


def request(path, data=None, form=False):
    if form:
        body = urllib.parse.urlencode(data).encode()
        ctype = "application/x-www-form-urlencoded"
    else:
        body = json.dumps(data).encode()
        ctype = "application/json"
    req = urllib.request.Request(base + path, body, {"Content-Type": ctype})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


for _ in range(120):
    try:
        urllib.request.urlopen(base + "/api/onboarding", timeout=5)
        break
    except Exception:
        time.sleep(2)

user = request(
    "/api/onboarding/users",
    {"client_id": client_id, "name": "Test", "username": "test",
     "password": "test-password-1", "language": "en"},
)
token = request(
    "/auth/token",
    {"grant_type": "authorization_code", "code": user["auth_code"], "client_id": client_id},
    form=True,
)
print(token["access_token"])
