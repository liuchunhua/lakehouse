#!/usr/bin/env python3
"""Idempotently configure the local Keycloak realm for Kyuubi REST auth.

Creates/updates (never deletes) the `lakehouse` realm, three clients, the
audience mapper and the local users admin/analyst/hive. All passwords and
client secrets are read from keycloak/.secrets.env (0600, not tracked) or the
environment; they and access tokens are never printed.

Local development only:
  * realm sslRequired=none because Keycloak is bound to 127.0.0.1:8080 over HTTP
  * kyuubi-local-cli has Direct Access Grants enabled only for local scripts
    and tests (a production deployment must disable this and use PKCE/device
    code for users + client credentials for automation)
"""

import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

REALM = "lakehouse"
BASE_DEFAULT = "http://127.0.0.1:8080"
USERS = {
    "admin": ("KYUUBI_ADMIN_PASSWORD", "admin@lakehouse.local", "Admin", "Kyuubi"),
    "analyst": ("KYUUBI_ANALYST_PASSWORD", "analyst@lakehouse.local", "Analyst", "Kyuubi"),
    "hive": ("KYUUBI_HIVE_PASSWORD", "hive@lakehouse.local", "Hive", "Kyuubi"),
}
CLIENTS = {
    "kyuubi-rest": {
        "publicClient": True,
        "standardFlowEnabled": True,
        "implicitFlowEnabled": False,
        "directAccessGrantsEnabled": False,
        "serviceAccountsEnabled": False,
        "redirectUris": [
            "http://127.0.0.1:8765/callback",
            "http://localhost:8765/callback",
        ],
        "webOrigins": ["http://127.0.0.1:8765", "http://localhost:8765"],
        "attributes": {
            "pkce.code.challenge.method": "S256",
            "oauth2.device.authorization.grant.enabled": "true",
        },
    },
    "kyuubi-local-cli": {
        "publicClient": False,
        "standardFlowEnabled": False,
        "implicitFlowEnabled": False,
        "directAccessGrantsEnabled": True,
        "serviceAccountsEnabled": False,
        "redirectUris": [],
        "webOrigins": [],
        "attributes": {},
    },
    "kyuubi-automation": {
        "publicClient": False,
        "standardFlowEnabled": False,
        "implicitFlowEnabled": False,
        "directAccessGrantsEnabled": False,
        "serviceAccountsEnabled": True,
        "redirectUris": [],
        "webOrigins": [],
        "attributes": {},
    },
}


class SetupError(RuntimeError):
    pass


def log(message):
    print("[keycloak-setup] %s" % message, flush=True)


def load_env(path):
    values = {}
    if not path:
        return values
    try:
        with open(path, encoding="utf-8") as handle:
            for raw in handle:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                values[key.strip()] = value.strip().strip('"').strip("'")
    except OSError as exc:
        raise SetupError("cannot read secrets file: %s" % exc)
    return values


def get_secret(secrets, name):
    value = os.environ.get(name) or secrets.get(name)
    if not value:
        raise SetupError("missing required secret: %s" % name)
    return value


def request(base, method, path, token=None, body=None, form=None, accept=(200, 201, 204)):
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    else:
        data = None
    req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode(errors="replace")
            if resp.status not in accept:
                raise SetupError("%s %s returned HTTP %s" % (method, path, resp.status))
            return resp.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as exc:
        detail = ""
        try:
            obj = json.loads(exc.read().decode(errors="replace"))
            if isinstance(obj, dict):
                detail = obj.get("errorMessage") or obj.get("error_description") or ""
        except Exception:
            detail = ""
        detail = str(detail).replace("\n", " ")[:300]
        raise SetupError(
            "%s %s -> HTTP %s%s" % (method, path, exc.code, (": " + detail) if detail else "")
        )
    except urllib.error.URLError as exc:
        raise SetupError("Keycloak unreachable (%s): %s" % (base, exc.reason))


def request_allow_404(base, method, path, token=None, body=None):
    try:
        return request(base, method, path, token=token, body=body)
    except SetupError as exc:
        if "HTTP 404" in str(exc):
            return 404, None
        raise


def admin_token(base, secrets):
    username = get_secret(secrets, "KEYCLOAK_ADMIN_USERNAME")
    password = get_secret(secrets, "KEYCLOAK_ADMIN_PASSWORD")
    _, payload = request(
        base,
        "POST",
        "/realms/master/protocol/openid-connect/token",
        form={
            "grant_type": "password",
            "client_id": "admin-cli",
            "username": username,
            "password": password,
        },
    )
    token = payload.get("access_token") if isinstance(payload, dict) else None
    if not token:
        raise SetupError("master-realm admin token response did not contain access_token")
    return token


def ensure_realm(base, token):
    realm_body = {
        "realm": REALM,
        "enabled": True,
        "registrationAllowed": False,
        "registrationEmailAsUsername": False,
        "verifyEmail": False,
        "loginWithEmailAllowed": True,
        "duplicateEmailsAllowed": False,
        # Local HTTP on loopback only; production must use HTTPS/TLS.
        "sslRequired": "none",
        "accessTokenLifespan": 900,
        "ssoSessionIdleTimeout": 1800,
        "ssoSessionMaxLifespan": 28800,
        "revokeRefreshToken": True,
        "refreshTokenMaxReuse": 0,
    }
    status, current = request_allow_404(base, "GET", "/admin/realms/" + REALM, token=token)
    if status == 404:
        request(base, "POST", "/admin/realms", token=token, body=realm_body)
        log("created realm %s" % REALM)
        return
    merged = dict(current or {})
    merged.update(realm_body)
    request(base, "PUT", "/admin/realms/" + REALM, token=token, body=merged)
    log("realm %s already exists; settings ensured" % REALM)


def ensure_client(base, token, client_id, spec, secrets):
    _, found = request(
        base,
        "GET",
        "/admin/realms/%s/clients?clientId=%s" % (REALM, urllib.parse.quote(client_id)),
        token=token,
    )
    if found:
        current = found[0]
        payload = dict(current)
        payload.update(spec)
        payload["protocol"] = "openid-connect"
        payload["enabled"] = True
        if not spec.get("publicClient", False):
            if client_id == "kyuubi-local-cli":
                payload["secret"] = get_secret(secrets, "KYUUBI_LOCAL_CLI_CLIENT_SECRET")
            elif client_id == "kyuubi-automation":
                payload["secret"] = get_secret(secrets, "KYUUBI_AUTOMATION_CLIENT_SECRET")
        request(base, "PUT", "/admin/realms/%s/clients/%s" % (REALM, current["id"]),
                token=token, body=payload)
        action = "updated"
    else:
        payload = dict(spec)
        payload.update({
            "clientId": client_id,
            "name": {
                "kyuubi-rest": "Kyuubi REST (interactive, PKCE)",
                "kyuubi-local-cli": "Kyuubi local CLI (dev-only Direct Access Grants)",
                "kyuubi-automation": "Kyuubi automation (client credentials)",
            }.get(client_id, client_id),
            "protocol": "openid-connect",
            "enabled": True,
        })
        if not spec.get("publicClient", False):
            if client_id == "kyuubi-local-cli":
                payload["secret"] = get_secret(secrets, "KYUUBI_LOCAL_CLI_CLIENT_SECRET")
            elif client_id == "kyuubi-automation":
                payload["secret"] = get_secret(secrets, "KYUUBI_AUTOMATION_CLIENT_SECRET")
        request(base, "POST", "/admin/realms/%s/clients" % REALM, token=token, body=payload)
        _, again = request(
            base,
            "GET",
            "/admin/realms/%s/clients?clientId=%s" % (REALM, urllib.parse.quote(client_id)),
            token=token,
        )
        current = again[0]
        action = "created"
    client_uuid = current["id"]
    ensure_audience_mapper(base, token, client_uuid)
    log("%s client %s (uuid=%s)" % (action, client_id, client_uuid))
    return client_uuid


def ensure_audience_mapper(base, token, client_uuid):
    mapper_name = "kyuubi-audience"
    mapper = {
        "name": mapper_name,
        "protocol": "openid-connect",
        "protocolMapper": "oidc-audience-mapper",
        "consentRequired": False,
        "config": {
            "included.custom.audience": "kyuubi",
            "access.token.claim": "true",
            "id.token.claim": "false",
            "introspection.token.claim": "true",
        },
    }
    _, mappers = request(
        base,
        "GET",
        "/admin/realms/%s/clients/%s/protocol-mappers/models" % (REALM, client_uuid),
        token=token,
    )
    existing = next((m for m in (mappers or []) if m.get("name") == mapper_name), None)
    if existing:
        update = dict(mapper)
        update["id"] = existing["id"]
        request(
            base,
            "PUT",
            "/admin/realms/%s/clients/%s/protocol-mappers/models/%s"
            % (REALM, client_uuid, existing["id"]),
            token=token,
            body=update,
        )
    else:
        request(
            base,
            "POST",
            "/admin/realms/%s/clients/%s/protocol-mappers/models" % (REALM, client_uuid),
            token=token,
            body=mapper,
        )


def ensure_user(base, token, username, password, email, first_name, last_name):
    _, found = request(
        base,
        "GET",
        "/admin/realms/%s/users?username=%s&exact=true"
        % (REALM, urllib.parse.quote(username)),
        token=token,
    )
    if found:
        current = found[0]
        payload = dict(current)
        payload.update({
            "enabled": True,
            "email": email,
            "firstName": first_name,
            "lastName": last_name,
            "emailVerified": True,
            "requiredActions": [],
        })
        request(base, "PUT", "/admin/realms/%s/users/%s" % (REALM, current["id"]),
                token=token, body=payload)
        user_id = current["id"]
        action = "updated"
    else:
        user_body = {
            "username": username,
            "enabled": True,
            "email": email,
            "firstName": first_name,
            "lastName": last_name,
            "emailVerified": True,
            "requiredActions": [],
        }
        request(base, "POST", "/admin/realms/%s/users" % REALM, token=token, body=user_body)
        _, again = request(
            base,
            "GET",
            "/admin/realms/%s/users?username=%s&exact=true"
            % (REALM, urllib.parse.quote(username)),
            token=token,
        )
        user_id = again[0]["id"]
        action = "created"
    # Deterministic local-dev passwords: keep the stored credentials in sync
    # with the 0600 secrets file so get-token.sh/up.sh are reproducible.
    request(
        base,
        "PUT",
        "/admin/realms/%s/users/%s/reset-password" % (REALM, user_id),
        token=token,
        body={"type": "password", "value": password, "temporary": False},
    )
    log("%s realm user %s (uuid=%s)" % (action, username, user_id))
    return user_id


def decode_jwt_payload(token):
    parts = token.split(".")
    if len(parts) != 3:
        raise SetupError("token is not a three-part JWT")
    padded = parts[1] + "=" * (-len(parts[1]) % 4)
    return json.loads(base64.urlsafe_b64decode(padded.encode()).decode())


def token_for_user(base, token_url, username, password, client_secret):
    _, payload = request(
        base,
        "POST",
        token_url,
        form={
            "grant_type": "password",
            "client_id": "kyuubi-local-cli",
            "client_secret": client_secret,
            "username": username,
            "password": password,
            "scope": "openid profile",
        },
    )
    access = payload.get("access_token") if isinstance(payload, dict) else None
    if not access:
        raise SetupError("token response for %s did not contain access_token" % username)
    return access


def token_for_client(base, token_url, client_id, client_secret):
    _, payload = request(
        base,
        "POST",
        token_url,
        form={
            "grant_type": "client_credentials",
            "client_id": client_id,
            "client_secret": client_secret,
        },
    )
    access = payload.get("access_token") if isinstance(payload, dict) else None
    if not access:
        raise SetupError("client-credentials response did not contain access_token")
    return access


def verify(base, secrets):
    token_url = "/realms/%s/protocol/openid-connect/token" % REALM
    cli_secret = get_secret(secrets, "KYUUBI_LOCAL_CLI_CLIENT_SECRET")
    expected_issuer = base + "/realms/" + REALM
    expected_azp = {"kyuubi-local-cli", "kyuubi-automation", "kyuubi-rest"}
    token = token_for_user(base, token_url, "admin", get_secret(secrets, "KYUUBI_ADMIN_PASSWORD"),
                           cli_secret)
    claims = decode_jwt_payload(token)
    aud = claims.get("aud")
    aud_list = aud if isinstance(aud, list) else [aud]
    if claims.get("iss") != expected_issuer:
        raise SetupError("token issuer mismatch: expected %s, got %s"
                         % (expected_issuer, claims.get("iss")))
    if "kyuubi" not in aud_list:
        raise SetupError("token aud does not contain kyuubi: %r" % (aud,))
    if claims.get("azp") not in expected_azp:
        raise SetupError("token azp not in allowed set: %r" % (claims.get("azp"),))
    if claims.get("preferred_username") != "admin":
        raise SetupError("token username mismatch: %r" % (claims.get("preferred_username"),))
    log("verified admin token: iss=%s aud=%s azp=%s preferred_username=%s typ=%s"
        % (claims.get("iss"), aud_list, claims.get("azp"),
           claims.get("preferred_username"), claims.get("typ")))

    for username, secret_key in (("analyst", "KYUUBI_ANALYST_PASSWORD"),
                                 ("hive", "KYUUBI_HIVE_PASSWORD")):
        token = token_for_user(base, token_url, username, get_secret(secrets, secret_key), cli_secret)
        claims = decode_jwt_payload(token)
        if claims.get("preferred_username") != username:
            raise SetupError("token for %s has unexpected preferred_username" % username)
        log("verified %s token (preferred_username=%s)" % (username, username))

    automation_secret = get_secret(secrets, "KYUUBI_AUTOMATION_CLIENT_SECRET")
    try:
        token = token_for_client(base, token_url, "kyuubi-automation", automation_secret)
        claims = decode_jwt_payload(token)
        log("verified kyuubi-automation client-credentials token: "
            "azp=%s preferred_username=%r typ=%s"
            % (claims.get("azp"), claims.get("preferred_username"), claims.get("typ")))
    except SetupError as exc:
        log("WARN: kyuubi-automation client-credentials verification failed: %s" % exc)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Configure local Keycloak realm for Kyuubi")
    parser.add_argument("--base", default=os.environ.get("KEYCLOAK_BASE_URL", BASE_DEFAULT))
    parser.add_argument("--secrets-file", default=None)
    parser.add_argument("--skip-verify", action="store_true")
    args = parser.parse_args(argv)
    base = args.base.rstrip("/")
    secrets_file = args.secrets_file
    if not secrets_file:
        secrets_file = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".secrets.env")
    try:
        secrets = load_env(secrets_file)
        token = admin_token(base, secrets)
        ensure_realm(base, token)
        for client_id, spec in CLIENTS.items():
            ensure_client(base, token, client_id, spec, secrets)
        for username, (secret_key, email, first_name, last_name) in USERS.items():
            ensure_user(base, token, username, get_secret(secrets, secret_key),
                        email, first_name, last_name)
        log("realm/clients/users ensured (no secrets or tokens printed)")
        if not args.skip_verify:
            verify(base, secrets)
    except SetupError as exc:
        print("[keycloak-setup] ERROR: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
