# Kyuubi Keycloak Bearer provider

`kyuubi-auth-keycloak` is the Kyuubi 1.13 `CUSTOM` Bearer authentication plugin
for the local Keycloak OIDC setup. It is used by the REST-only Kyuubi frontend
and is mounted into `/opt/kyuubi/jars/`.

## What it does

- Implements `org.apache.kyuubi.service.authentication.TokenAuthenticationProvider`
  as `com.lakehouse.kyuubi.auth.KeycloakBearerProvider`.
- Reads the Bearer token from Kyuubi's REST authentication handler.
- Verifies the JWT signature (RS256) against the realm JWKS.
- Requires the configured `iss`, an `aud` containing `KEYCLOAK_AUDIENCE`, an
  allowed `azp`, `typ=Bearer`, and a valid `exp`/`nbf` (with clock skew).
- Rejects ID tokens, refresh tokens, tokens for other clients, and tokens with
  missing or unsafe usernames.
- Returns a `java.security.Principal` whose name is Keycloak's
  `preferred_username` (configurable claim), which Kyuubi uses as the session
  user for Spark/Ranger authorization.

No extra runtime library is needed: the plugin uses JDK 17, Jackson already
shipped with Kyuubi, and the Kyuubi authentication API. JWKS responses are
cached statically per URI because Kyuubi creates a provider instance per
request; unknown `kid`s trigger a rate-limited refresh. Tokens, passwords and
client secrets are never logged or included in authentication errors.

## Configuration (environment variables)

Compose injects these into the Kyuubi container:

| Variable | Value in this stack |
|---|---|
| `KEYCLOAK_ISSUER` | `http://127.0.0.1:8080/realms/lakehouse` |
| `KEYCLOAK_JWKS_URI` | `http://keycloak:8080/realms/lakehouse/protocol/openid-connect/certs` |
| `KEYCLOAK_AUDIENCE` | `kyuubi` |
| `KEYCLOAK_ALLOWED_AZP` | `kyuubi-rest,kyuubi-local-cli,kyuubi-automation` |
| `KEYCLOAK_USERNAME_CLAIM` | optional; default `preferred_username` |
| `KEYCLOAK_CLOCK_SKEW_SECONDS` | optional; default 60 |
| `KEYCLOAK_JWKS_CACHE_SECONDS` | optional; default 300 |
| `KEYCLOAK_HTTP_TIMEOUT_SECONDS` | optional; default 10 |

The provider requires the first four; it fails authentication closed when they
are missing or invalid.

## Build (no host Java/Maven)

The host has no Java; the existing local Kyuubi/Spark image provides JDK 17.
The build does not pull images or add dependencies:

```bash
cd /mnt/STORE/lakehouse
bash kyuubi-auth-keycloak/build.sh
# -> jars/kyuubi-auth-keycloak-1.0.0.jar (ignored by Git)
```

The build runs `javac --release 17 -Xlint:all -Werror` against
`/opt/kyuubi/jars/*` inside `localhost/kyuubi-spark:1.13.0` and copies the JAR
to `jars/`. `jars/*` is ignored by Git; the Compose file mounts the JAR into
the Kyuubi container.

## Self-tests

```bash
bash kyuubi-auth-keycloak/test.sh
```

The test starts an in-container JWKS endpoint with a generated RSA key and
signs tokens with varied claims. It covers: valid access token (array and
string audiences), service-account username, bad signature, malformed JWT,
`alg=none`, `alg=HS256`, expired, not-yet-valid, wrong issuer, wrong audience,
wrong `azp`, missing/ID/refresh `typ`, missing username, path-traversal
username, missing `exp`, unknown `kid`, and a tampered payload. It does not
need Keycloak to be running.

The end-to-end Keycloak token check is performed by `keycloak/setup.py`,
`keycloak/up.sh`, and the Kyuubi REST acceptance tests.

## Limitations

- RS256 only; the Keycloak realm must use RS256 (the default). ES256/PS256 are
  rejected.
- Local JWT validation with short-lived tokens; no token introspection/instant
  revocation (Keycloak disabled/revoked users keep access until token expiry).
- Only Bearer REST authentication is wired. Thrift/beeline and Basic auth are
  intentionally removed in the REST-only design.
- The plugin is an in-repo support artifact, not an upstream Kyuubi extension;
  revalidate it against Kyuubi upgrades.
