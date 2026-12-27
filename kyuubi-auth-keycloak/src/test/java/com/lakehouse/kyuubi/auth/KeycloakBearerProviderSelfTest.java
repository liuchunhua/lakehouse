package com.lakehouse.kyuubi.auth;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.sun.net.httpserver.HttpServer;

import javax.security.sasl.AuthenticationException;
import java.math.BigInteger;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.Principal;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.interfaces.RSAPublicKey;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Self-contained tests for KeycloakBearerProvider. It starts a local JWKS HTTP
 * endpoint, generates RSA keys and signs JWTs with various good/bad claims; it
 * has no dependency on Keycloak being up. Run through test.sh.
 */
public final class KeycloakBearerProviderSelfTest {
  private static final ObjectMapper MAPPER = new ObjectMapper();
  private static final String ISSUER = "http://issuer.test/realms/lakehouse";
  private static final String AUDIENCE = "kyuubi";
  private static final int PORT = 18087;

  private static int passed;
  private static int failed;

  public static void main(String[] args) throws Exception {
    expectEnv();
    final KeyPair good = rsaKeyPair();
    final KeyPair other = rsaKeyPair();
    final String jwks = jwksJson((RSAPublicKey) good.getPublic());

    final HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", PORT), 0);
    server.createContext("/jwks", exchange -> {
      final byte[] body = jwks.getBytes(StandardCharsets.UTF_8);
      exchange.getResponseHeaders().set("Content-Type", "application/json");
      exchange.sendResponseHeaders(200, body.length);
      exchange.getResponseBody().write(body);
      exchange.close();
    });
    server.start();
    try {
      final long now = Instant.now().getEpochSecond();

      Map<String, Object> claims = baseClaims(now);
      claims.put("aud", List.of("kyuubi", "account"));
      expectOk("valid access token (aud array)", sign(claims, good, "test-key"), "admin");

      claims = baseClaims(now);
      claims.put("aud", "kyuubi");
      claims.put("preferred_username", "analyst");
      expectOk("valid access token (aud string)", sign(claims, good, "test-key"), "analyst");

      claims = baseClaims(now);
      claims.put("preferred_username", "service-account-kyuubi-automation");
      claims.put("azp", "kyuubi-automation");
      expectOk("valid service-account token", sign(claims, good, "test-key"),
          "service-account-kyuubi-automation");

      claims = baseClaims(now);
      expectRejected("bad signature (different RSA key)", sign(claims, other, "test-key"));
      expectRejected("malformed token", "not-a-jwt");

      claims = baseClaims(now);
      expectRejected("alg none", signWithHeader(claims, good, "test-key", "none"));
      expectRejected("alg HS256", signWithHeader(claims, good, "test-key", "HS256"));

      claims = baseClaims(now);
      claims.put("exp", now - 120);
      expectRejected("expired token", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("nbf", now + 300);
      expectRejected("not-yet-valid token", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("iss", "http://issuer.test/realms/other");
      expectRejected("wrong issuer", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("aud", List.of("account"));
      expectRejected("wrong audience", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("azp", "some-other-client");
      expectRejected("wrong authorized party", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.remove("typ");
      expectRejected("missing typ", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("typ", "ID");
      expectRejected("ID token typ", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("typ", "Refresh");
      expectRejected("refresh token typ", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.remove("preferred_username");
      expectRejected("missing username", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.put("preferred_username", "../admin");
      expectRejected("path-traversal username", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      claims.remove("exp");
      expectRejected("missing exp", sign(claims, good, "test-key"));

      claims = baseClaims(now);
      expectRejected("unknown kid", sign(claims, good, "unknown-kid"));

      claims = baseClaims(now);
      claims.put("preferred_username", "admin");
      final String valid = sign(claims, good, "test-key");
      final int dot = valid.indexOf('.');
      final int dot2 = valid.indexOf('.', dot + 1);
      final String tampered = valid.substring(0, dot + 1)
          + Base64.getUrlEncoder().withoutPadding().encodeToString(
              "{\"preferred_username\":\"root\"}".getBytes(StandardCharsets.UTF_8))
          + valid.substring(dot2);
      expectRejected("tampered payload", tampered);
    } finally {
      server.stop(0);
    }
    System.out.println("SELFTEST_RESULT=" + (failed == 0 ? "PASS" : "FAIL")
        + " passed=" + passed + " failed=" + failed);
    if (failed != 0) {
      System.exit(1);
    }
  }

  private static void expectEnv() {
    final String jwks = System.getenv("KEYCLOAK_JWKS_URI");
    if (!("http://127.0.0.1:" + PORT + "/jwks").equals(jwks)) {
      throw new IllegalStateException("test requires KEYCLOAK_JWKS_URI=http://127.0.0.1:"
          + PORT + "/jwks, got: " + jwks);
    }
    if (!ISSUER.equals(System.getenv("KEYCLOAK_ISSUER"))) {
      throw new IllegalStateException("test requires KEYCLOAK_ISSUER=" + ISSUER);
    }
  }

  private static Map<String, Object> baseClaims(long now) {
    final Map<String, Object> claims = new LinkedHashMap<>();
    claims.put("iss", ISSUER);
    claims.put("aud", List.of("kyuubi", "account"));
    claims.put("azp", "kyuubi-rest");
    claims.put("typ", "Bearer");
    claims.put("preferred_username", "admin");
    claims.put("sub", "00000000-0000-0000-0000-000000000001");
    claims.put("iat", now);
    claims.put("exp", now + 300);
    return claims;
  }

  private static void expectOk(String name, String token, String expectedUser) {
    try {
      final Principal principal = new KeycloakBearerProvider().authenticateToken(token);
      if (principal == null || !expectedUser.equals(principal.getName())) {
        fail(name, "unexpected principal: " + (principal == null ? "null" : principal.getName()));
      } else {
        pass(name);
      }
    } catch (Exception e) {
      fail(name, e.getClass().getSimpleName() + ": " + e.getMessage());
    }
  }

  private static void expectRejected(String name, String token) {
    try {
      new KeycloakBearerProvider().authenticateToken(token);
      fail(name, "token was accepted");
    } catch (AuthenticationException e) {
      pass(name + " (" + e.getMessage() + ")");
    } catch (Exception e) {
      fail(name, "wrong exception: " + e.getClass().getSimpleName());
    }
  }

  private static void pass(String name) {
    passed++;
    System.out.println("PASS: " + name);
  }

  private static void fail(String name, String reason) {
    failed++;
    System.out.println("FAIL: " + name + " -- " + reason);
  }

  private static KeyPair rsaKeyPair() throws Exception {
    final KeyPairGenerator generator = KeyPairGenerator.getInstance("RSA");
    generator.initialize(2048);
    return generator.generateKeyPair();
  }

  private static String jwksJson(RSAPublicKey key) throws Exception {
    final Map<String, Object> jwk = new LinkedHashMap<>();
    jwk.put("kty", "RSA");
    jwk.put("use", "sig");
    jwk.put("alg", "RS256");
    jwk.put("kid", "test-key");
    jwk.put("n", b64(key.getModulus()));
    jwk.put("e", b64(key.getPublicExponent()));
    final Map<String, Object> root = new LinkedHashMap<>();
    root.put("keys", List.of(jwk));
    return MAPPER.writeValueAsString(root);
  }

  private static String b64(BigInteger value) {
    byte[] bytes = value.toByteArray();
    if (bytes.length > 1 && bytes[0] == 0) {
      final byte[] trimmed = new byte[bytes.length - 1];
      System.arraycopy(bytes, 1, trimmed, 0, trimmed.length);
      bytes = trimmed;
    }
    return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
  }

  private static String sign(Map<String, Object> claims, KeyPair key, String kid)
      throws Exception {
    return signWithHeader(claims, key, kid, "RS256");
  }

  private static String signWithHeader(Map<String, Object> claims, KeyPair key, String kid,
      String alg) throws Exception {
    final Map<String, Object> header = new LinkedHashMap<>();
    header.put("alg", alg);
    header.put("typ", "JWT");
    header.put("kid", kid);
    final String headerB64 = encodeJson(header);
    final String payloadB64 = encodeJson(claims);
    final String signingInput = headerB64 + "." + payloadB64;
    final byte[] signatureBytes;
    if ("RS256".equals(alg)) {
      final Signature signer = Signature.getInstance("SHA256withRSA");
      signer.initSign(key.getPrivate());
      signer.update(signingInput.getBytes(StandardCharsets.US_ASCII));
      signatureBytes = signer.sign();
    } else {
      signatureBytes = "not-a-valid-rs256-signature".getBytes(StandardCharsets.UTF_8);
    }
    return signingInput + "."
        + Base64.getUrlEncoder().withoutPadding().encodeToString(signatureBytes);
  }

  private static String encodeJson(Map<String, Object> value) throws Exception {
    return Base64.getUrlEncoder().withoutPadding()
        .encodeToString(MAPPER.writeValueAsBytes(value));
  }
}
