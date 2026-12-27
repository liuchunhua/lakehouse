#!/usr/bin/env python3
"""Fetch a Keycloak access token for the local Kyuubi dev stack.

Usage (normally via keycloak/get-token.sh):
  get_token.py user <username>
  get_token.py client <client_id>

User mode uses the confidential `kyuubi-local-cli` client with Keycloak Direct
Access Grants (a LOCAL-DEV-ONLY exception; production must use browser/device
authorization-code flows or client credentials). Client mode uses the
client-credentials grant (used by `kyuubi-automation`).

The access token is written to stdout and nowhere else. Passwords and client
secrets come from environment variables populated by get-token.sh; neither
they nor the token are ever printed.
"""

import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request


def fail(message):
    print("get-token: %s" % message, file=sys.stderr)
    return 1


def token_request(form):
    url = os.environ.get(
        "KEYCLOAK_TOKEN_URL",
        "http://127.0.0.1:8080/realms/lakehouse/protocol/openid-connect/token",
    )
    data = urllib.parse.urlencode(form).encode()
    req = urllib.request.Request(
        url,
        data=data,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            payload = json.loads(resp.read().decode())
    except urllib.error.HTTPError as exc:
        # Do not dump the response body: keep error output free of credentials.
        raise RuntimeError("Keycloak token endpoint returned HTTP %d" % exc.code)
    except urllib.error.URLError as exc:
        raise RuntimeError("Keycloak unreachable: %s" % exc.reason)
    token = payload.get("access_token")
    if not token or not isinstance(token, str):
        raise RuntimeError("Keycloak token response did not contain access_token")
    return token


def main(argv):
    if len(argv) != 2 or argv[0] not in ("user", "client"):
        return fail("usage: get_token.py user <username> | client <client_id>")
    mode, subject = argv[0], argv[1]
    try:
        if mode == "user":
            username = subject
            if not username or any(c in username for c in " \t\r\n"):
                return fail("invalid username")
            password = os.environ.get("KYUUBI_LOGIN_PASSWORD", "")
            client_secret = os.environ.get("KYUUBI_LOCAL_CLI_CLIENT_SECRET", "")
            if not password or not client_secret:
                return fail("missing local CLI credentials (is keycloak/.secrets.env present?)")
            token = token_request(
                {
                    "grant_type": "password",
                    "client_id": "kyuubi-local-cli",
                    "client_secret": client_secret,
                    "username": username,
                    "password": password,
                    "scope": "openid profile",
                }
            )
        else:
            client_id = subject
            if client_id == "kyuubi-automation":
                client_secret = os.environ.get("KYUUBI_AUTOMATION_CLIENT_SECRET", "")
            elif client_id == "kyuubi-local-cli":
                client_secret = os.environ.get("KYUUBI_LOCAL_CLI_CLIENT_SECRET", "")
            else:
                return fail("unsupported confidential client for client-credentials mode")
            if not client_secret:
                return fail("missing client secret for %s" % client_id)
            token = token_request(
                {
                    "grant_type": "client_credentials",
                    "client_id": client_id,
                    "client_secret": client_secret,
                }
            )
    except RuntimeError as exc:
        return fail(str(exc))
    sys.stdout.write(token + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
