package com.lakehouse.kyuubi.auth;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.apache.kyuubi.service.authentication.TokenAuthenticationProvider;
import org.apache.kyuubi.service.authentication.TokenCredential;

import javax.security.sasl.AuthenticationException;
import java.math.BigInteger;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.Principal;
import java.security.PublicKey;
import java.security.Signature;
import java.security.interfaces.RSAPublicKey;
import java.security.spec.RSAPublicKeySpec;
import java.time.Duration;
import java.time.Instant;
import java.util.Base64;
import java.util.Collections;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Pattern;

/**
 * Kyuubi CUSTOM Bearer provider for Keycloak-issued OIDC access tokens.
 *
 * <p>The class intentionally has no dependency beyond the JDK, Jackson (already
 * shipped in Kyuubi's classpath) and the Kyuubi authentication API. It verifies
 * RS256 signatures against the realm JWKS and enforces issuer, audience, azp,
 * token-type and lifetime claims before returning the Keycloak username as a
 * {@link Principal}.
 */
public final class KeycloakBearerProvider implements TokenAuthenticationProvider {

  private static final ObjectMapper MAPPER = new ObjectMapper();
  private static final HttpClient HTTP = HttpClient.newBuilder()
      .connectTimeout(Duration.ofSeconds(5))
      .followRedirects(HttpClient.Redirect.NORMAL)
      .build();
  private static final Map<String, JwksCache> JWKS_CACHES = new ConcurrentHashMap<>();
  private static final Pattern USERNAME = Pattern.compile(
      "^[A-Za-z0-9_@-](?:[A-Za-z0-9._@-]{0,62}[A-Za-z0-9_@-])?$");
  private static final String ALLOWED_ALG = "RS256";
  private static final long DEFAULT_CLOCK_SKEW_SECONDS = 60L;
  private static final long DEFAULT_CACHE_TTL_SECONDS = 300L;
  private static final long DEFAULT_HTTP_TIMEOUT_SECONDS = 10L;
  private static final long MIN_FORCE_REFRESH_MILLIS = 10_000L;
  private static final int MAX_TOKEN_CHARS = 16_384;

  public KeycloakBearerProvider() {
    // ClassUtils.createInstance supports a no-arg constructor and a
    // (KyuubiConf) constructor. No KyuubiConf fields are needed here; the
    // deployment-specific values are read from the environment.
  }

  @Override
  public Principal authenticate(TokenCredential credential) throws AuthenticationException {
    if (credential == null) {
      throw new AuthenticationException("Missing bearer token");
    }
    final String token;
    try {
      token = credential.token();
    } catch (RuntimeException e) {
      throw new AuthenticationException("Missing bearer token");
    }
    if (token == null || token.isBlank()) {
      throw new AuthenticationException("Missing bearer token");
    }
    try {
      return authenticateToken(token.trim());
    } catch (AuthenticationException e) {
      throw e;
    } catch (RuntimeException e) {
      // Never include the token or parser exception text (which may quote the
      // token) in the authentication error returned to Kyuubi/logs.
      throw new AuthenticationException("Bearer token validation failed");
    }
  }

  /**
   * Validate a raw access token and return the authenticated principal.
   * Package-private so the in-container test harness can exercise the exact
   * validation path without constructing Scala's TokenCredential type.
   */
  Principal authenticateToken(String token) throws AuthenticationException {
    if (token.length() > MAX_TOKEN_CHARS) {
      throw new AuthenticationException("Bearer token is too large");
    }
    final Config cfg = Config.fromEnv();
    final String[] parts = token.split("\\.", -1);
    if (parts.length != 3 || parts[0].isEmpty() || parts[1].isEmpty() || parts[2].isEmpty()) {
      throw new AuthenticationException("Malformed bearer token");
    }

    final JsonNode header = parseJson(decodeBase64Url(parts[0], "header"), "header");
    if (!ALLOWED_ALG.equals(text(header, "alg"))) {
      throw new AuthenticationException("Unsupported token signing algorithm");
    }
    final String kid = text(header, "kid");

    final JwksCache cache = JWKS_CACHES.computeIfAbsent(cfg.jwksUri, JwksCache::new);
    Map<String, RSAPublicKey> keys = cache.getKeys(false, cfg);
    RSAPublicKey signingKey = null;
    if (kid != null) {
      signingKey = keys.get(kid);
      if (signingKey == null) {
        // A key may have rotated since the cache was filled. Refresh once, but
        // the cache rate-limits forced refreshes to avoid an attacker turning
        // unknown kids into a JWKS request flood.
        signingKey = cache.getKeys(true, cfg).get(kid);
      }
      if (signingKey == null) {
        throw new AuthenticationException("Unknown token signing key");
      }
    } else if (keys.size() == 1) {
      signingKey = keys.values().iterator().next();
    } else {
      throw new AuthenticationException("Missing token signing key id");
    }

    final byte[] signatureBytes = decodeBase64Url(parts[2], "signature");
    if (!verifyRs256(signingKey, parts[0] + "." + parts[1], signatureBytes)) {
      throw new AuthenticationException("Invalid token signature");
    }

    final JsonNode payload = parseJson(decodeBase64Url(parts[1], "payload"), "payload");

    final String issuer = text(payload, "iss");
    if (issuer == null || !issuer.equals(cfg.issuer)) {
      throw new AuthenticationException("Invalid token issuer");
    }
    if (!hasAudience(payload.get("aud"), cfg.audiences)) {
      throw new AuthenticationException("Invalid token audience");
    }
    final String azp = text(payload, "azp");
    if (azp == null || !cfg.allowedAzp.contains(azp)) {
      throw new AuthenticationException("Invalid token authorized party");
    }
    final String typ = text(payload, "typ");
    if (!"Bearer".equalsIgnoreCase(typ)) {
      // Reject ID tokens, refresh tokens and anything else that is not an OIDC
      // access token. Keycloak access tokens carry typ=Bearer.
      throw new AuthenticationException("Invalid token type");
    }

    final long now = Instant.now().getEpochSecond();
    final JsonNode exp = payload.get("exp");
    if (exp == null || !exp.isNumber()) {
      throw new AuthenticationException("Token is missing a valid expiry");
    }
    if (now - cfg.clockSkewSeconds > exp.asLong()) {
      throw new AuthenticationException("Token expired");
    }
    final JsonNode nbf = payload.get("nbf");
    if (nbf != null && nbf.isNumber() && now + cfg.clockSkewSeconds < nbf.asLong()) {
      throw new AuthenticationException("Token is not yet valid");
    }

    final String username = text(payload, cfg.usernameClaim);
    validateUsername(username);
    return new UserPrincipal(username);
  }

  private static void validateUsername(String username) throws AuthenticationException {
    if (username == null || username.length() > 64
        || !USERNAME.matcher(username).matches()
        || username.contains("..") || username.startsWith(".") || username.endsWith(".")) {
      throw new AuthenticationException("Token has no usable username claim");
    }
  }

  private static boolean verifyRs256(PublicKey key, String signingInput, byte[] signatureBytes) {
    try {
      final Signature verifier = Signature.getInstance("SHA256withRSA");
      verifier.initVerify(key);
      verifier.update(signingInput.getBytes(StandardCharsets.US_ASCII));
      return verifier.verify(signatureBytes);
    } catch (Exception e) {
      return false;
    }
  }

  private static JsonNode parseJson(byte[] bytes, String what) throws AuthenticationException {
    try {
      final JsonNode node = MAPPER.readTree(bytes);
      if (node == null || !node.isObject()) {
        throw new AuthenticationException("Malformed token " + what);
      }
      return node;
    } catch (AuthenticationException e) {
      throw e;
    } catch (Exception e) {
      // Do not propagate parser messages: they may include token fragments.
      throw new AuthenticationException("Malformed token " + what);
    }
  }

  private static byte[] decodeBase64Url(String value, String what) throws AuthenticationException {
    try {
      return Base64.getUrlDecoder().decode(value);
    } catch (IllegalArgumentException e) {
      throw new AuthenticationException("Malformed token " + what);
    }
  }

  private static String text(JsonNode node, String field) {
    if (node == null) {
      return null;
    }
    final JsonNode value = node.get(field);
    if (value == null || !value.isTextual()) {
      return null;
    }
    final String result = value.asText();
    return result.isEmpty() ? null : result;
  }

  private static boolean hasAudience(JsonNode aud, Set<String> expected) {
    if (aud == null) {
      return false;
    }
    if (aud.isTextual()) {
      return expected.contains(aud.asText());
    }
    if (aud.isArray()) {
      for (Iterator<JsonNode> it = aud.elements(); it.hasNext(); ) {
        final JsonNode item = it.next();
        if (item.isTextual() && expected.contains(item.asText())) {
          return true;
        }
      }
    }
    return false;
  }

  private static String env(String name, String defaultValue) {
    final String value = System.getenv(name);
    return (value == null || value.isBlank()) ? defaultValue : value.trim();
  }

  private static long envLong(String name, long defaultValue, long min, long max)
      throws AuthenticationException {
    final String raw = env(name, null);
    if (raw == null) {
      return defaultValue;
    }
    try {
      final long parsed = Long.parseLong(raw);
      if (parsed < min || parsed > max) {
        throw new NumberFormatException();
      }
      return parsed;
    } catch (NumberFormatException e) {
      throw new AuthenticationException("Invalid authentication configuration");
    }
  }

  private static Set<String> parseCsvEnv(String name, boolean required)
      throws AuthenticationException {
    final String raw = env(name, null);
    if (raw == null && required) {
      throw new AuthenticationException("Authentication provider is not configured");
    }
    if (raw == null) {
      return Collections.emptySet();
    }
    final Set<String> values = new HashSet<>();
    for (String part : raw.split(",")) {
      final String trimmed = part.trim();
      if (!trimmed.isEmpty()) {
        values.add(trimmed);
      }
    }
    if (values.isEmpty() && required) {
      throw new AuthenticationException("Authentication provider is not configured");
    }
    return values;
  }

  /**
   * Deployment configuration read from environment variables. It is read per
   * call because Kyuubi instantiates BearerAuthenticationHandler's provider for
   * each request; the parsed values are cheap and no secret is involved.
   */
  private static final class Config {
    final String issuer;
    final String jwksUri;
    final Set<String> audiences;
    final Set<String> allowedAzp;
    final String usernameClaim;
    final long clockSkewSeconds;
    final long cacheTtlSeconds;
    final long httpTimeoutSeconds;

    private Config(String issuer, String jwksUri, Set<String> audiences,
        Set<String> allowedAzp, String usernameClaim, long clockSkewSeconds,
        long cacheTtlSeconds, long httpTimeoutSeconds) {
      this.issuer = issuer;
      this.jwksUri = jwksUri;
      this.audiences = audiences;
      this.allowedAzp = allowedAzp;
      this.usernameClaim = usernameClaim;
      this.clockSkewSeconds = clockSkewSeconds;
      this.cacheTtlSeconds = cacheTtlSeconds;
      this.httpTimeoutSeconds = httpTimeoutSeconds;
    }

    static Config fromEnv() throws AuthenticationException {
      final String issuer = env("KEYCLOAK_ISSUER", null);
      final String jwksUri = env("KEYCLOAK_JWKS_URI", null);
      final Set<String> audiences = parseCsvEnv("KEYCLOAK_AUDIENCE", true);
      final Set<String> allowedAzp = parseCsvEnv("KEYCLOAK_ALLOWED_AZP", true);
      if (issuer == null || jwksUri == null) {
        throw new AuthenticationException("Authentication provider is not configured");
      }
      final String usernameClaim = env("KEYCLOAK_USERNAME_CLAIM", "preferred_username");
      if (!usernameClaim.matches("^[A-Za-z_][A-Za-z0-9_.-]*$")) {
        throw new AuthenticationException("Invalid authentication configuration");
      }
      return new Config(
          issuer,
          jwksUri,
          audiences,
          allowedAzp,
          usernameClaim,
          envLong("KEYCLOAK_CLOCK_SKEW_SECONDS", DEFAULT_CLOCK_SKEW_SECONDS, 0, 300),
          envLong("KEYCLOAK_JWKS_CACHE_SECONDS", DEFAULT_CACHE_TTL_SECONDS, 30, 3600),
          envLong("KEYCLOAK_HTTP_TIMEOUT_SECONDS", DEFAULT_HTTP_TIMEOUT_SECONDS, 1, 30));
    }
  }

  private static final class JwksCache {
    private final String uri;
    private final Object lock = new Object();
    private volatile Map<String, RSAPublicKey> keys = Collections.emptyMap();
    private volatile long fetchedAtMillis = 0L;
    private volatile long lastAttemptMillis = 0L;

    JwksCache(String uri) {
      this.uri = uri;
    }

    Map<String, RSAPublicKey> getKeys(boolean forceRefresh, Config cfg)
        throws AuthenticationException {
      final long now = System.currentTimeMillis();
      final Map<String, RSAPublicKey> current = keys;
      if (!forceRefresh && !current.isEmpty()
          && now - fetchedAtMillis < cfg.cacheTtlSeconds * 1000L) {
        return current;
      }
      synchronized (lock) {
        final long lockedNow = System.currentTimeMillis();
        final Map<String, RSAPublicKey> lockedCurrent = keys;
        if (!forceRefresh && !lockedCurrent.isEmpty()
            && lockedNow - fetchedAtMillis < cfg.cacheTtlSeconds * 1000L) {
          return lockedCurrent;
        }
        if (forceRefresh && !lockedCurrent.isEmpty()
            && lockedNow - lastAttemptMillis < MIN_FORCE_REFRESH_MILLIS) {
          return lockedCurrent;
        }
        lastAttemptMillis = lockedNow;
        try {
          final Map<String, RSAPublicKey> fresh = fetchKeys(uri, cfg.httpTimeoutSeconds);
          if (!fresh.isEmpty()) {
            keys = fresh;
            fetchedAtMillis = System.currentTimeMillis();
            return fresh;
          }
          if (!lockedCurrent.isEmpty()) {
            return lockedCurrent;
          }
          throw new AuthenticationException("Keycloak JWKS contains no usable signing keys");
        } catch (AuthenticationException e) {
          if (!lockedCurrent.isEmpty()) {
            // Keep serving already trusted, cached keys during a JWKS outage.
            return lockedCurrent;
          }
          throw e;
        } catch (Exception e) {
          if (!lockedCurrent.isEmpty()) {
            return lockedCurrent;
          }
          throw new AuthenticationException("Unable to fetch Keycloak signing keys");
        }
      }
    }
  }

  private static Map<String, RSAPublicKey> fetchKeys(String jwksUri, long timeoutSeconds)
      throws Exception {
    final HttpRequest request = HttpRequest.newBuilder(URI.create(jwksUri))
        .timeout(Duration.ofSeconds(timeoutSeconds))
        .header("Accept", "application/json")
        .GET()
        .build();
    final HttpResponse<String> response = HTTP.send(request, HttpResponse.BodyHandlers.ofString());
    if (response.statusCode() != 200) {
      throw new AuthenticationException("Unable to fetch Keycloak signing keys");
    }
    final JsonNode root = MAPPER.readTree(response.body());
    final JsonNode keyNodes = root == null ? null : root.get("keys");
    if (keyNodes == null || !keyNodes.isArray()) {
      throw new AuthenticationException("Keycloak JWKS response is malformed");
    }
    final Map<String, RSAPublicKey> parsed = new ConcurrentHashMap<>();
    int index = 0;
    for (Iterator<JsonNode> it = keyNodes.elements(); it.hasNext(); index++) {
      final JsonNode keyNode = it.next();
      if (keyNode == null || !keyNode.isObject()) {
        continue;
      }
      if (!"RSA".equals(text(keyNode, "kty"))) {
        continue;
      }
      final String use = text(keyNode, "use");
      if (use != null && !"sig".equals(use)) {
        continue;
      }
      final String alg = text(keyNode, "alg");
      if (alg != null && !ALLOWED_ALG.equals(alg)) {
        continue;
      }
      final String n = text(keyNode, "n");
      final String e = text(keyNode, "e");
      if (n == null || e == null) {
        continue;
      }
      try {
        final BigInteger modulus = new BigInteger(1, Base64.getUrlDecoder().decode(n));
        final BigInteger exponent = new BigInteger(1, Base64.getUrlDecoder().decode(e));
        final PublicKey publicKey = KeyFactory.getInstance("RSA")
            .generatePublic(new RSAPublicKeySpec(modulus, exponent));
        if (!(publicKey instanceof RSAPublicKey)) {
          continue;
        }
        final String kid = text(keyNode, "kid");
        parsed.put(kid == null ? ("#key-" + index) : kid, (RSAPublicKey) publicKey);
      } catch (Exception ignored) {
        // Ignore malformed/incompatible keys; keep the rest of the JWKS.
      }
    }
    return parsed;
  }

  private static final class UserPrincipal implements Principal {
    private final String name;

    UserPrincipal(String name) {
      this.name = name;
    }

    @Override
    public String getName() {
      return name;
    }

    @Override
    public String toString() {
      return name;
    }

    @Override
    public boolean equals(Object other) {
      return other instanceof UserPrincipal && name.equals(((UserPrincipal) other).name);
    }

    @Override
    public int hashCode() {
      return name.hashCode();
    }
  }
}
