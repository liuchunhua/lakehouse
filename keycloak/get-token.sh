#!/usr/bin/env bash
# Print a Keycloak access token for the local Kyuubi dev stack.
#
#   keycloak/get-token.sh <username>              # admin | analyst | hive
#   keycloak/get-token.sh --client-credentials kyuubi-automation
#
# The token is written to stdout only; passwords/client secrets are loaded from
# keycloak/.secrets.env (0600, not tracked) and never printed. Direct Access
# Grants are enabled only for the local-dev `kyuubi-local-cli` client; this is
# NOT a production authentication flow (use Authorization Code + PKCE / Device
# Code for interactive users, Client Credentials for automation).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS="${ROOT}/keycloak/.secrets.env"

if [ ! -f "${SECRETS}" ]; then
    echo "get-token: ${SECRETS} not found; run bash keycloak/up.sh first" >&2
    exit 1
fi
chmod 600 "${SECRETS}" 2>/dev/null || true

# shellcheck disable=SC1090
set -a
. "${SECRETS}"
set +a

unset KYUUBI_LOGIN_PASSWORD
if [ "$#" -eq 2 ] && [ "$1" = "--client-credentials" ]; then
    exec python3 -B "${ROOT}/keycloak/get_token.py" client "$2"
elif [ "$#" -eq 1 ]; then
    case "$1" in
        admin)   export KYUUBI_LOGIN_PASSWORD="${KYUUBI_ADMIN_PASSWORD:?missing in .secrets.env}" ;;
        analyst) export KYUUBI_LOGIN_PASSWORD="${KYUUBI_ANALYST_PASSWORD:?missing in .secrets.env}" ;;
        hive)    export KYUUBI_LOGIN_PASSWORD="${KYUUBI_HIVE_PASSWORD:?missing in .secrets.env}" ;;
        *) echo "get-token: unknown local user '$1' (expected admin, analyst, or hive)" >&2; exit 2 ;;
    esac
    exec python3 -B "${ROOT}/keycloak/get_token.py" user "$1"
else
    echo "usage: keycloak/get-token.sh <admin|analyst|hive> | --client-credentials <client-id>" >&2
    exit 2
fi
