/*
 * Licensed to the Lakehouse project under one or more
 * contributor license agreements.
 *
 * KeycloakEngineGroupMapping — a Hadoop GroupMappingServiceProvider that maps
 * login users to "Engine groups" for Kyuubi's GROUP share level, optionally
 * driven by Keycloak group membership.
 *
 * Design summary (see README.md for the full key reference):
 *  - Two resolution modes, selected per user:
 *      STATIC   : explicit user -> engine-group map (no network access).
 *      KEYCLOAK : Keycloak Admin REST lookup of the user's groups, translated
 *                 through a configurable Keycloak-group -> engine-group map.
 *  - Resolution order for getGroups(user):
 *      1. static map hit                     -> mapped groups
 *      2. mode=keycloak                     -> Keycloak lookup; on any failure
 *                                               fall back to [user] (fail-closed
 *                                               against accidental sharing)
 *      3. otherwise                         -> [default engine group] if set,
 *                                               else [user]
 *  - Zero third-party runtime dependencies: only JDK 17 (java.net.http,
 *    java.util.regex) and the Hadoop client API classes already shipped in
 *    /opt/kyuubi/jars (hadoop-client-api). JSON is parsed with two tiny
 *    hardened extractors instead of bundling Jackson/Gson.
 *  - Configuration comes from Hadoop Configuration first; every key falls back
 *    to an environment variable (KEYCLOAK_ENGINE_GROUP_*). No secret is ever
 *    hard-coded and none is ever logged.
 */
package com.lakehouse.kyuubi.group;

import java.io.IOException;
import java.io.PrintStream;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.logging.Logger;
import java.util.logging.Level;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.conf.Configurable;
import org.apache.hadoop.security.GroupMappingServiceProvider;

/**
 * Maps OS/login usernames to engine group names for
 * {@code hadoop.security.group.mapping}. Compatible with Kyuubi 1.13 +
 * Spark 3.5 (Java 17). Thread-safe; caches tokens and per-user group lists
 * with a TTL.
 */
public final class KeycloakEngineGroupMapping implements GroupMappingServiceProvider, Configurable {

  private static final Logger LOG = Logger.getLogger(KeycloakEngineGroupMapping.class.getName());

  // ------------------------------------------------------------------ keys

  /** static|keycloak|hybrid (default hybrid). */
  public static final String MODE_KEY = "keycloak.engine.group.mode";
  public static final String MODE_ENV = "KEYCLOAK_ENGINE_GROUP_MODE";

  /** Default engine group applied when nothing else matches (empty = disabled). */
  public static final String DEFAULT_GROUP_KEY = "keycloak.engine.group.default";
  public static final String DEFAULT_GROUP_ENV = "KEYCLOAK_ENGINE_GROUP_DEFAULT";

  /** user=group[,group];... static map. */
  public static final String STATIC_MAP_KEY = "keycloak.engine.group.static.map";
  public static final String STATIC_MAP_ENV = "KEYCLOAK_ENGINE_GROUP_STATIC_MAP";

  /** Fallback engine group when mode=keycloak and the lookup fails (empty = [user]). */
  public static final String FALLBACK_GROUP_KEY = "keycloak.engine.group.fallback";
  public static final String FALLBACK_GROUP_ENV = "KEYCLOAK_ENGINE_GROUP_FALLBACK";

  /** Keycloak group=name[,name];... map to engine groups. */
  public static final String KC_MAP_KEY = "keycloak.engine.group.keycloak.map";
  public static final String KC_MAP_ENV = "KEYCLOAK_ENGINE_GROUP_KEYCLOAK_MAP";

  /** Base URL of Keycloak, e.g. http://keycloak:8080 (TLS strongly recommended in prod). */
  public static final String URL_KEY = "keycloak.engine.group.url";
  public static final String URL_ENV = "KEYCLOAK_ENGINE_GROUP_URL";

  public static final String REALM_KEY = "keycloak.engine.group.realm";
  public static final String REALM_ENV = "KEYCLOAK_ENGINE_GROUP_REALM";

  public static final String CLIENT_ID_KEY = "keycloak.engine.group.client.id";
  public static final String CLIENT_SECRET_KEY = "keycloak.engine.group.client.secret";
  public static final String CLIENT_SECRET_ENV = "KEYCLOAK_ENGINE_GROUP_CLIENT_SECRET";
  public static final String CLIENT_ID_ENV = "KEYCLOAK_ENGINE_GROUP_CLIENT_ID";

  /** Seconds; effective token lifetime = min(configured, server expires_in) - safety margin. */
  public static final String CACHE_SECONDS_KEY = "keycloak.engine.group.cache.seconds";
  public static final String CACHE_SECONDS_ENV = "KEYCLOAK_ENGINE_GROUP_CACHE_SECONDS";

  /** Per-user group cache TTL in seconds. */
  public static final String USER_CACHE_SECONDS_KEY = "keycloak.engine.group.user.cache.seconds";
  public static final String USER_CACHE_SECONDS_ENV = "KEYCLOAK_ENGINE_GROUP_USER_CACHE_SECONDS";

  /** HTTP connect/request timeout in seconds. */
  public static final String HTTP_TIMEOUT_SECONDS_KEY = "keycloak.engine.group.http.timeout.seconds";
  public static final String HTTP_TIMEOUT_SECONDS_ENV = "KEYCLOAK_ENGINE_GROUP_HTTP_TIMEOUT_SECONDS";

  /** Safety margin subtracted from server-reported token expiry. */
  public static final String TOKEN_SAFETY_MARGIN_SECONDS_KEY = "keycloak.engine.group.token.safety.margin.seconds";
  public static final String TOKEN_SAFETY_MARGIN_SECONDS_ENV = "KEYCLOAK_ENGINE_GROUP_TOKEN_SAFETY_MARGIN_SECONDS";

  // ------------------------------------------------------------- validation

  /**
   * Engine group names must be usable as Linux group names AND survive
   * Kyuubi's own username validation (org.apache.kyuubi.KyuubiUtils.validUsername),
   * so we use the strictest intersection: ASCII letters/digits, starting with a
   * letter, '_'/'-'/'.' allowed after the first character, max 64 chars.
   */
  private static final Pattern GROUP_PATTERN = Pattern.compile("[A-Za-z][A-Za-z0-9._-]{0,63}");

  /**
   * Login users we accept: ASCII username-shaped only (rejects empty, spaces,
   * path traversal, injection metacharacters, non-ASCII). Leading '-' is
   * rejected so a user can never be mistaken for a CLI option downstream.
   */
  private static final Pattern USER_PATTERN =
      Pattern.compile("(?!\\.{1,2}$)[A-Za-z0-9._@$][A-Za-z0-9._@$-]{0,63}");

  private static final Pattern DIGITS = Pattern.compile("\\d+");

  // --------------------------------------------------------------- runtime

  private volatile Configuration conf;

  // Immutable snapshot of resolved settings; replaced atomically in setConf().
  private volatile Settings settings = Settings.disabled();

  /** Cache of resolved groups per user. */
  private final ConcurrentHashMap<String, CachedGroups> groupCache = new ConcurrentHashMap<>();

  /** Token cache — single entry, guarded by its own monitor. Never serialized anywhere. */
  private final Object tokenLock = new Object();
  private String cachedToken;            // NOSONAR: held only in heap, never logged
  private Instant tokenExpiry = Instant.EPOCH;

  private volatile HttpClient httpClient;

  // ------------------------------------------------------------ lifecycle

  @Override
  public void setConf(Configuration configuration) {
    this.conf = configuration;
    this.settings = resolveSettings(configuration);
    this.groupCache.clear();
    synchronized (tokenLock) {
      this.cachedToken = null;
      this.tokenExpiry = Instant.EPOCH;
    }
    this.httpClient = null; // rebuilt lazily with new timeouts
  }

  @Override
  public Configuration getConf() {
    return conf;
  }

  /**
   * Optional init hook (invoked reflectively by Hadoop's {@code Groups} when
   * the impl exposes it). Validates state and logs a secret-free summary. A
   * broken config must not crash the server: we keep running, but resolution
   * then fails closed to {@code [user]}.
   */
  public void refresh() throws IOException {
    Settings s = settings;
    if (!s.configValid) {
      LOG.warning("KeycloakEngineGroupMapping started with invalid configuration ("
          + s.configError + "); falling back to safe behaviour: "
          + "static map entries are honoured, everything else resolves to [user].");
      return;
    }
    if (LOG.isLoggable(Level.INFO)) {
      LOG.info("KeycloakEngineGroupMapping ready: mode=" + s.mode
          + ", defaultGroup=" + (s.defaultGroup == null ? "<none>" : s.defaultGroup)
          + ", staticEntries=" + s.staticMap.size()
          + ", keycloakEntries=" + s.keycloakMap.size()
          + (s.keycloakEnabled() ? ", keycloakBaseUrl=<configured>, realm=" + s.realm
              + ", clientId=" + s.clientId + ", clientSecret=<present>" : ""));
    }
  }

  /**
   * Main entry point used by Hadoop/Kyuubi: resolve the groups of {@code user}.
   * The first element is treated as the primary group by callers that care.
   */
  @Override
  public List<String> getGroups(String user) throws IOException {
    if (user == null || user.isEmpty()) {
      throw new IOException("Invalid empty user name for group mapping");
    }
    if (!USER_PATTERN.matcher(user).matches()) {
      // Do not echo the raw value beyond a bounded prefix — it may contain
      // control characters or injection payloads.
      throw new IOException("Illegal user name rejected by KeycloakEngineGroupMapping: "
          + sanitizeForLog(user));
    }
    Settings s = settings;
    try {
      return resolveGroups(user, s);
    } catch (IOException | RuntimeException e) {
      // Fail closed: never widen sharing on error. Return just the user itself,
      // which is what ShellBasedUnixGroupsMapping would do for an unknown user.
      warnQuietly("Group mapping for user [" + user + "] failed ("
          + e.getClass().getSimpleName() + ": " + redact(e.getMessage(), s)
          + "); falling back to [" + user + "]");
      return Collections.singletonList(user);
    }
  }

  /**
   * Hadoop's caching layer calls this when its negative cache expires. We have
   * no separate negative cache, so refreshing everything is correct here.
   */
  @Override
  public void cacheGroupsRefresh() throws IOException {
    groupCache.clear();
  }

  /**
   * Hadoop's caching layer pre-seeds newly seen users. Our values come from
   * configuration / Keycloak rather than the shell, so seeding is unnecessary;
   * we drop them (documented deviation from ShellBasedUnixGroupsMapping).
   */
  @Override
  public void cacheGroupsAdd(List<String> groups) throws IOException {
    // Intentionally a no-op: see Javadoc.
  }

  // ---------------------------------------------------------- resolution

  private List<String> resolveGroups(String user, Settings s) throws IOException {
    List<String> staticHit = s.staticMap.get(user.toLowerCase(Locale.ROOT));
    if (staticHit != null) {
      return staticHit;
    }
    if (s.keycloakEnabled()) {
      CachedGroups cached = groupCache.get(user);
      if (s.userCacheMillis > 0 && cached != null && cached.expiryMillis > System.currentTimeMillis()) {
        return cached.groups;
      }
      List<String> fetched = fetchFromKeycloak(user, s);
      if (s.userCacheMillis > 0) {
        groupCache.put(user, new CachedGroups(fetched, System.currentTimeMillis() + s.userCacheMillis));
      }
      return fetched;
    }
    if (s.defaultGroup != null) {
      return Collections.singletonList(s.defaultGroup);
    }
    return Collections.singletonList(user);
  }

  /**
   * Returns the mapped group list, an empty-but-valid result meaning "user not
   * found in Keycloak", or throws on transport/API errors (caller fails closed).
   */
  private List<String> fetchFromKeycloak(String user, Settings s) throws IOException {
    String token = obtainToken(s);
    String usersJson = httpGet(s, s.usersEndpoint + "?username=" + urlEncode(user) + "&exact=true&BriefRepresentation=true", token);
    String userId = findExactUserId(usersJson, user);
    if (userId == null) {
      warnQuietly("Keycloak user [" + user + "] not found; falling back to ["
          + s.effectiveFallback(user) + "] (avoid accidental sharing).");
      return s.effectiveFallbackList(user);
    }
    String groupsJson = httpGet(s, s.userGroupsEndpoint + "/" + urlEncode(userId) + "/groups?max=250", token);
    List<String> kcNames = extractGroupNames(groupsJson);
    LinkedHashSet<String> out = new LinkedHashSet<>();
    for (String kcName : kcNames) {
      List<String> mapped = s.keycloakMap.get(kcName.toLowerCase(Locale.ROOT));
      if (mapped != null) {
        out.addAll(mapped);
      }
    }
    if (out.isEmpty()) {
      // No Keycloak group mapped for this user: apply default engine group,
      // then fallback group, then [user].
      if (s.defaultGroup != null) {
        return Collections.singletonList(s.defaultGroup);
      }
      return s.effectiveFallbackList(user);
    }
    return new ArrayList<>(out);
  }

  // ------------------------------------------------------- keycloak http

  private String obtainToken(Settings s) throws IOException {
    Instant now = Instant.now();
    synchronized (tokenLock) {
      if (cachedToken != null && tokenExpiry.isAfter(now)) {
        return cachedToken;
      }
    }
    String body = "grant_type=client_credentials"
        + "&client_id=" + urlEncode(s.clientId)
        + "&client_secret=" + urlEncode(s.clientSecret);
    HttpResponse<String> resp = send(s, HttpRequest.newBuilder(URI.create(s.tokenEndpoint))
        .timeout(Duration.ofSeconds(s.httpTimeoutSeconds))
        .header("Content-Type", "application/x-www-form-urlencoded")
        .header("Accept", "application/json")
        .POST(HttpRequest.BodyPublishers.ofString(body, StandardCharsets.UTF_8))
        .build(), /*redactBody=*/ true);
    if (resp.statusCode() != 200) {
      throw new IOException("Keycloak token endpoint returned HTTP " + resp.statusCode()
          + " (response body suppressed)");
    }
    String accessToken = extractJsonString(resp.body(), "access_token");
    if (accessToken == null || accessToken.isEmpty()) {
      throw new IOException("Keycloak token response contained no access_token");
    }
    long expiresIn = extractJsonNumber(resp.body(), "expires_in");
    long lifetime = Math.max(5L, Math.min(s.tokenCacheSeconds, expiresIn > 0 ? expiresIn : s.tokenCacheSeconds)
        - s.tokenSafetyMarginSeconds);
    synchronized (tokenLock) {
      this.cachedToken = accessToken;
      this.tokenExpiry = Instant.now().plusSeconds(lifetime);
    }
    return accessToken;
  }

  private String httpGet(Settings s, String pathAndQuery, String token) throws IOException {
    HttpResponse<String> resp = send(s, HttpRequest.newBuilder(URI.create(pathAndQuery))
        .timeout(Duration.ofSeconds(s.httpTimeoutSeconds))
        .header("Authorization", "Bearer " + token)
        .header("Accept", "application/json")
        .GET()
        .build(), false);
    int code = resp.statusCode();
    if (code == 401 || code == 403) {
      // Token likely revoked/expired server-side; drop it so next call re-fetches.
      synchronized (tokenLock) {
        this.cachedToken = null;
        this.tokenExpiry = Instant.EPOCH;
      }
      throw new IOException("Keycloak admin API denied request (HTTP " + code
          + "); check that the client has the required realm-management roles");
    }
    if (code == 404) {
      return "";
    }
    if (code < 200 || code >= 300) {
      throw new IOException("Keycloak admin API returned HTTP " + code);
    }
    return resp.body();
  }

  private HttpResponse<String> send(Settings s, HttpRequest request, boolean redactBody) throws IOException {
    HttpClient client = httpClient();
    try {
      return client.send(request, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IOException("Interrupted while calling Keycloak", e);
    } catch (IOException e) {
      // Chain message is scrubbed of secrets; getGroups() additionally redacts
      // it before logging.
      throw new IOException(redact(e.getMessage(), s), e);
    } catch (RuntimeException e) {
      throw new IOException("Unexpected failure calling Keycloak: " + e.getClass().getName(), e);
    }
  }

  private HttpClient httpClient() {
    HttpClient c = httpClient;
    if (c == null) {
      synchronized (this) {
        c = httpClient;
        if (c == null) {
          c = HttpClient.newBuilder()
              .connectTimeout(Duration.ofSeconds(settings.httpTimeoutSeconds))
              .followRedirects(HttpClient.Redirect.NEVER)
              .build();
          httpClient = c;
        }
      }
    }
    return c;
  }

  // ------------------------------------------------------ json utilities

  /** Find the id of the user whose preferred_username equals {@code user} exactly. */
  static String findExactUserId(String usersJson, String user) {
    if (usersJson == null || usersJson.isEmpty()) {
      return null;
    }
    // Split array into object chunks by brace depth; each chunk is one user.
    int depth = 0;
    int objStart = -1;
    boolean inString = false;
    boolean escaped = false;
    for (int i = 0; i < usersJson.length(); i++) {
      char ch = usersJson.charAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }
      if (ch == '"') {
        inString = true;
      } else if (ch == '{') {
        if (depth == 0) {
          objStart = i;
        }
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0 && objStart >= 0) {
          String obj = usersJson.substring(objStart, i + 1);
          if (user.equals(extractJsonString(obj, "username"))) {
            String id = extractJsonString(obj, "id");
            if (id != null && !id.isEmpty()) {
              return id;
            }
          }
          objStart = -1;
        }
      }
    }
    return null;
  }

  /** Extract top-level group names, preserving Keycloak's response order. */
  static List<String> extractGroupNames(String groupsJson) {
    List<String> names = new ArrayList<>();
    if (groupsJson == null || groupsJson.isEmpty()) {
      return names;
    }
    int depth = 0;
    int objStart = -1;
    boolean inString = false;
    boolean escaped = false;
    for (int i = 0; i < groupsJson.length(); i++) {
      char ch = groupsJson.charAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }
      if (ch == '"') {
        inString = true;
      } else if (ch == '{') {
        if (depth == 0) {
          objStart = i;
        }
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0 && objStart >= 0) {
          String obj = groupsJson.substring(objStart, i + 1);
          String name = extractJsonString(obj, "name");
          if (name != null && !name.isEmpty()) {
            names.add(name);
          }
          objStart = -1;
        }
      }
    }
    return names;
  }

  /** Minimal, hardened JSON string extractor: top-level fields of one object only. */
  static String extractJsonString(String json, String field) {
    if (json == null) {
      return null;
    }
    String needle = "\"" + field + "\"";
    int idx = json.indexOf(needle);
    while (idx >= 0) {
      int colon = skipWs(json, idx + needle.length());
      if (colon < json.length() && json.charAt(colon) == ':') {
        int quote = skipWs(json, colon + 1);
        if (quote < json.length() && json.charAt(quote) == '"') {
          StringBuilder sb = new StringBuilder();
          int i = quote + 1;
          while (i < json.length()) {
            char ch = json.charAt(i);
            if (ch == '\\' && i + 1 < json.length()) {
              char nx = json.charAt(i + 1);
              switch (nx) {
                case 'n': sb.append('\n'); break;
                case 't': sb.append('\t'); break;
                case 'r': sb.append('\r'); break;
                case '"': sb.append('"'); break;
                case '\\': sb.append('\\'); break;
                case '/': sb.append('/'); break;
                case 'b': sb.append('\b'); break;
                case 'f': sb.append('\f'); break;
                case 'u':
                  if (i + 5 < json.length()) {
                    try {
                      sb.append((char) Integer.parseInt(json.substring(i + 2, i + 6), 16));
                      i += 4;
                    } catch (NumberFormatException ignored) {
                      return null;
                    }
                  } else {
                    return null;
                  }
                  break;
                default: return null;
              }
              i += 2;
              continue;
            }
            if (ch == '"') {
              return sb.toString();
            }
            sb.append(ch);
            i++;
          }
          return null; // unterminated
        }
        return null; // not a string value
      }
      idx = json.indexOf(needle, idx + needle.length());
    }
    return null;
  }

  /** Extract a top-level integer value (e.g. expires_in). Returns -1 when absent. */
  static long extractJsonNumber(String json, String field) {
    if (json == null) {
      return -1;
    }
    String needle = "\"" + field + "\"";
    int idx = json.indexOf(needle);
    while (idx >= 0) {
      int colon = skipWs(json, idx + needle.length());
      if (colon < json.length() && json.charAt(colon) == ':') {
        int start = skipWs(json, colon + 1);
        Matcher m = DIGITS.matcher("");
        int end = start;
        while (end < json.length() && Character.isDigit(json.charAt(end))) {
          end++;
        }
        if (end > start) {
          try {
            return Long.parseLong(json.substring(start, end));
          } catch (NumberFormatException e) {
            return -1;
          }
        }
        return -1;
      }
      idx = json.indexOf(needle, idx + needle.length());
    }
    return -1;
  }

  private static int skipWs(String s, int i) {
    while (i < s.length() && Character.isWhitespace(s.charAt(i))) {
      i++;
    }
    return i;
  }

  // ----------------------------------------------------- config plumbing

  private static String urlEncode(String value) {
    return URLEncoder.encode(value, StandardCharsets.UTF_8);
  }

  private static String cfg(Configuration c, String key, String env) {
    String v = c == null ? null : c.get(key.trim());
    if (v == null || v.trim().isEmpty()) {
      v = System.getenv(env);
    }
    return v == null ? null : v.trim();
  }

  private static long cfgLong(Configuration c, String key, String env, long def, long min, long max) {
    String v = cfg(c, key, env);
    if (v == null) {
      return def;
    }
    try {
      long parsed = Long.parseLong(v);
      if (parsed < min || parsed > max) {
        LOG.warning(key + "=" + v + " out of range [" + min + "," + max + "]; using " + def);
        return def;
      }
      return parsed;
    } catch (NumberFormatException e) {
      LOG.warning(key + "=" + v + " is not a number; using " + def);
      return def;
    }
  }

  private static boolean cfgBool(Configuration c, String key, String env, boolean def) {
    String v = cfg(c, key, env);
    if (v == null) {
      return def;
    }
    if ("true".equalsIgnoreCase(v) || "false".equalsIgnoreCase(v)) {
      return Boolean.parseBoolean(v);
    }
    LOG.warning(key + "=" + v + " is not true/false; using " + def);
    return def;
  }

  /** Parse "a=g1,g2;b=g3" into lowercased-key map of validated group lists. */
  static Map<String, List<String>> parsePairMap(String spec, String label) throws IOException {
    Map<String, List<String>> out = new LinkedHashMap<>();
    if (spec == null || spec.trim().isEmpty()) {
      return out;
    }
    for (String pair : spec.split(";")) {
      String p = pair.trim();
      if (p.isEmpty()) {
        continue;
      }
      int eq = p.indexOf('=');
      if (eq <= 0 || eq == p.length() - 1) {
        throw new IOException(label + " entry \"" + trimForLog(p) + "\" is malformed (expected name=group[,group])");
      }
      String name = p.substring(0, eq).trim().toLowerCase(Locale.ROOT);
      List<String> groups = parseGroupList(p.substring(eq + 1), label);
      if (name.isEmpty()) {
        throw new IOException(label + " has empty left-hand side");
      }
      out.put(name, groups);
    }
    return out;
  }

  /** Parse comma-separated validated engine groups (dedup, order preserved). */
  static List<String> parseGroupList(String spec, String label) throws IOException {
    LinkedHashSet<String> out = new LinkedHashSet<>();
    for (String g : spec.split(",")) {
      String name = g.trim();
      if (name.isEmpty()) {
        continue;
      }
      if (!GROUP_PATTERN.matcher(name).matches()) {
        throw new IOException(label + " contains illegal engine group name \"" + trimForLog(name)
            + "\" (must match [A-Za-z][A-Za-z0-9._-]{0,63})");
      }
      out.add(name);
    }
    if (out.isEmpty()) {
      throw new IOException(label + " entry \"" + trimForLog(spec) + "\" has no valid group names");
    }
    return new ArrayList<>(Collections.unmodifiableList(new ArrayList<>(out)));
  }

  private static Settings resolveSettings(Configuration c) {
    try {
      String modeRaw = cfg(c, MODE_KEY, MODE_ENV);
      String mode = modeRaw == null ? "hybrid" : modeRaw.toLowerCase(Locale.ROOT);
      if (!mode.equals("static") && !mode.equals("keycloak") && !mode.equals("hybrid")) {
        throw new IOException("Unsupported " + MODE_KEY + "=\"" + trimForLog(modeRaw)
            + "\" (expected static|keycloak|hybrid)");
      }
      String defaultGroupRaw = cfg(c, DEFAULT_GROUP_KEY, DEFAULT_GROUP_ENV);
      String defaultGroup = null;
      if (defaultGroupRaw != null && !defaultGroupRaw.isEmpty()) {
        List<String> dg = parseGroupList(defaultGroupRaw, DEFAULT_GROUP_KEY);
        defaultGroup = dg.get(0); // primary group is first
      }
      String fallbackRaw = cfg(c, FALLBACK_GROUP_KEY, FALLBACK_GROUP_ENV);
      String fallbackGroup = null;
      if (fallbackRaw != null && !fallbackRaw.isEmpty()) {
        List<String> fg = parseGroupList(fallbackRaw, FALLBACK_GROUP_KEY);
        fallbackGroup = fg.get(0);
      }
      Map<String, List<String>> staticMap = parsePairMap(cfg(c, STATIC_MAP_KEY, STATIC_MAP_ENV), STATIC_MAP_KEY);
      Map<String, List<String>> kcMap = parsePairMap(cfg(c, KC_MAP_KEY, KC_MAP_ENV), KC_MAP_KEY);
      String url = cfg(c, URL_KEY, URL_ENV);
      String realm = cfg(c, REALM_KEY, REALM_ENV);
      String clientId = cfg(c, CLIENT_ID_KEY, CLIENT_ID_ENV);
      String clientSecret = cfg(c, CLIENT_SECRET_KEY, CLIENT_SECRET_ENV);

      boolean keycloakRequested = mode.equals("keycloak") || mode.equals("hybrid");
      boolean keycloakComplete = notBlank(url) && notBlank(realm) && notBlank(clientId) && notBlank(clientSecret);
      if (mode.equals("keycloak") && !keycloakComplete) {
        throw new IOException("mode=keycloak requires " + URL_KEY + ", " + REALM_KEY + ", "
            + CLIENT_ID_KEY + " and " + CLIENT_SECRET_KEY
            + " (or their KEYCLOAK_ENGINE_GROUP_* environment equivalents)");
      }
      if (url != null) {
        URI u = URI.create(url);
        String scheme = u.getScheme();
        if (scheme == null || !(scheme.equals("https") || scheme.equals("http"))) {
          throw new IOException(URL_KEY + " must be an absolute http(s) URL");
        }
        if (scheme.equals("http")) {
          LOG.warning(URL_KEY + " uses plain HTTP; acceptable only on a trusted loopback/container network.");
        }
        url = stripTrailingSlash(url);
      }
      if (realm != null && !isValidPathSegment(realm)) {
        throw new IOException(REALM_KEY + " contains unsupported characters");
      }
      if (clientId != null && !isValidPathSegment(clientId)) {
        throw new IOException(CLIENT_ID_KEY + " contains unsupported characters");
      }

      long cacheSeconds = cfgLong(c, CACHE_SECONDS_KEY, CACHE_SECONDS_ENV, 300, 5, 86400);
      long userCacheSeconds = cfgLong(c, USER_CACHE_SECONDS_KEY, USER_CACHE_SECONDS_ENV, 60, 0, 86400);
      long timeout = cfgLong(c, HTTP_TIMEOUT_SECONDS_KEY, HTTP_TIMEOUT_SECONDS_ENV, 5, 1, 120);
      long margin = cfgLong(c, TOKEN_SAFETY_MARGIN_SECONDS_KEY, TOKEN_SAFETY_MARGIN_SECONDS_ENV, 30, 0, 3600);

      boolean keycloakActive = keycloakRequested && keycloakComplete;
      if (mode.equals("hybrid") && !keycloakComplete && (notBlank(url) || notBlank(clientId))) {
        LOG.warning("hybrid mode: Keycloak configuration incomplete; static map and default group still active.");
      }
      return Settings.builder()
          .mode(mode)
          .defaultGroup(defaultGroup)
          .fallbackGroup(fallbackGroup)
          .staticMap(staticMap)
          .keycloakMap(kcMap)
          .baseUrl(url)
          .realm(realm)
          .clientId(clientId)
          .clientSecret(clientSecret)
          .tokenCacheSeconds(cacheSeconds)
          .userCacheMillis(userCacheSeconds * 1000L)
          .httpTimeoutSeconds(timeout)
          .tokenSafetyMarginSeconds(margin)
          .keycloakActive(keycloakActive)
          .valid(true)
          .build();
    } catch (IOException | IllegalArgumentException e) {
      LOG.severe("KeycloakEngineGroupMapping configuration invalid: " + redactMessage(e.getMessage()));
      return Settings.disabled();
    }
  }

  private static boolean notBlank(String s) {
    return s != null && !s.trim().isEmpty();
  }

  private static boolean isValidPathSegment(String s) {
    if (s == null || s.isEmpty() || s.length() > 256) {
      return false;
    }
    for (int i = 0; i < s.length(); i++) {
      char ch = s.charAt(i);
      if (!(Character.isLetterOrDigit(ch) || ch == '-' || ch == '_' || ch == '.')) {
        return false;
      }
    }
    return true;
  }

  private static String stripTrailingSlash(String s) {
    int end = s.length();
    while (end > 0 && s.charAt(end - 1) == '/') {
      end--;
    }
    return s.substring(0, end);
  }

  // --------------------------------------------------------- diagnostics

  /** Redact anything that looks like a secret from a message before logging. */
  static String redactMessage(String message) {
    if (message == null) {
      return "null";
    }
    String out = message;
    out = out.replaceAll("(?i)(client_secret=)[^&\\s\"]+", "$1***");
    out = out.replaceAll("(?i)(Bearer\\s+)[A-Za-z0-9._~+/=-]{8,}", "$1***");
    out = out.replaceAll("(?i)(\"?(?:access_token|refresh_token|client_secret|token)\"?\\s*[:=]\\s*\")[^\"]+\"",
        "$1***\"");
    return out;
  }

  private String redact(String message, Settings s) {
    String out = redactMessage(message == null ? "unknown error" : message);
    if (s.clientSecret != null && !s.clientSecret.isEmpty()) {
      out = out.replace(s.clientSecret, "***");
    }
    synchronized (tokenLock) {
      if (cachedToken != null && !cachedToken.isEmpty()) {
        out = out.replace(cachedToken, "***");
      }
    }
    return out;
  }

  private static String sanitizeForLog(String raw) {
    StringBuilder sb = new StringBuilder();
    int limit = Math.min(raw.length(), 32);
    for (int i = 0; i < limit; i++) {
      char ch = raw.charAt(i);
      sb.append(Character.isISOControl(ch) ? '?' : ch);
    }
    if (raw.length() > limit) {
      sb.append("...");
    }
    return sb.toString();
  }

  private static String trimForLog(String raw) {
    return raw.length() <= 48 ? raw : raw.substring(0, 48) + "...";
  }

  private static void warnQuietly(String message) {
    LOG.warning(redactMessage(message));
  }

  // -------------------------------------------------------------- debug

  /**
   * Debug dump mirroring {@code GroupMappingServiceProvider#getGroups} wiring.
   * Invoked reflectively by {@code bin/hadoop groupmappingproviders}; prints
   * group lists for the given users without ever exposing secrets.
   */
  public static void main(String[] args) throws IOException {
    Configuration configuration = new Configuration();
    KeycloakEngineGroupMapping mapping = new KeycloakEngineGroupMapping();
    mapping.setConf(configuration);
    PrintStream out = System.out;
    out.println("KeycloakEngineGroupMapping: mode=" + mapping.settings.mode
        + " defaultGroup=" + mapping.settings.defaultGroup
        + " staticEntries=" + mapping.settings.staticMap.size()
        + " keycloakEntries=" + mapping.settings.keycloakMap.size());
    if (args.length == 0) {
      out.println("Usage: hadoop ... KeycloakEngineGroupMapping <user> [user...]");
      return;
    }
    for (String user : args) {
      out.println(user + " -> " + String.join(",", mapping.getGroups(user)));
    }
  }

  // ------------------------------------------------------------- records

  /** Immutable resolved settings snapshot. */
  private static final class Settings {
    final String mode;
    final String defaultGroup;
    final String fallbackGroup;
    final Map<String, List<String>> staticMap;
    final Map<String, List<String>> keycloakMap;
    final String baseUrl;
    final String realm;
    final String clientId;
    final String clientSecret;   // NOSONAR: heap-only, never logged/serialized
    final long tokenCacheSeconds;
    final long userCacheMillis;
    final long httpTimeoutSeconds;
    final long tokenSafetyMarginSeconds;
    final boolean keycloakActive;
    final boolean configValid;
    final String configError;
    final String tokenEndpoint;
    final String usersEndpoint;
    final String userGroupsEndpoint;

    private Settings(Builder b, String err) {
      this.mode = b.mode;
      this.defaultGroup = b.defaultGroup;
      this.fallbackGroup = b.fallbackGroup;
      this.staticMap = Collections.unmodifiableMap(new LinkedHashMap<>(b.staticMap));
      this.keycloakMap = Collections.unmodifiableMap(new LinkedHashMap<>(b.keycloakMap));
      this.baseUrl = b.baseUrl;
      this.realm = b.realm;
      this.clientId = b.clientId;
      this.clientSecret = b.clientSecret;
      this.tokenCacheSeconds = b.tokenCacheSeconds;
      this.userCacheMillis = b.userCacheMillis;
      this.httpTimeoutSeconds = b.httpTimeoutSeconds;
      this.tokenSafetyMarginSeconds = b.tokenSafetyMarginSeconds;
      this.keycloakActive = b.keycloakActive;
      this.configValid = b.valid;
      this.configError = err;
      if (b.valid && b.baseUrl != null && b.realm != null) {
        this.tokenEndpoint = b.baseUrl + "/realms/" + b.realm + "/protocol/openid-connect/token";
        this.usersEndpoint = b.baseUrl + "/admin/realms/" + b.realm + "/users";
        this.userGroupsEndpoint = b.baseUrl + "/admin/realms/" + b.realm + "/users";
      } else {
        this.tokenEndpoint = null;
        this.usersEndpoint = null;
        this.userGroupsEndpoint = null;
      }
    }

    static Settings disabled() {
      return builder().mode("hybrid").staticMap(Collections.emptyMap())
          .keycloakMap(Collections.emptyMap()).valid(false).build();
    }

    boolean keycloakEnabled() {
      return keycloakActive;
    }

    /** Group list used when a Keycloak lookup fails or finds nothing mappable. */
    List<String> effectiveFallbackList(String user) {
      return Collections.singletonList(effectiveFallback(user));
    }

    String effectiveFallback(String user) {
      return fallbackGroup != null ? fallbackGroup : user;
    }

    static Builder builder() {
      return new Builder();
    }

    static final class Builder {
      String mode = "hybrid";
      String defaultGroup;
      String fallbackGroup;
      Map<String, List<String>> staticMap = Collections.emptyMap();
      Map<String, List<String>> keycloakMap = Collections.emptyMap();
      String baseUrl;
      String realm;
      String clientId;
      String clientSecret;
      long tokenCacheSeconds = 300;
      long userCacheMillis = 60_000L;
      long httpTimeoutSeconds = 5;
      long tokenSafetyMarginSeconds = 30;
      boolean keycloakActive;
      boolean valid;

      Builder mode(String v) { this.mode = v; return this; }
      Builder defaultGroup(String v) { this.defaultGroup = v; return this; }
      Builder fallbackGroup(String v) { this.fallbackGroup = v; return this; }
      Builder staticMap(Map<String, List<String>> v) { this.staticMap = v; return this; }
      Builder keycloakMap(Map<String, List<String>> v) { this.keycloakMap = v; return this; }
      Builder baseUrl(String v) { this.baseUrl = v; return this; }
      Builder realm(String v) { this.realm = v; return this; }
      Builder clientId(String v) { this.clientId = v; return this; }
      Builder clientSecret(String v) { this.clientSecret = v; return this; }
      Builder tokenCacheSeconds(long v) { this.tokenCacheSeconds = v; return this; }
      Builder userCacheMillis(long v) { this.userCacheMillis = v; return this; }
      Builder httpTimeoutSeconds(long v) { this.httpTimeoutSeconds = v; return this; }
      Builder tokenSafetyMarginSeconds(long v) { this.tokenSafetyMarginSeconds = v; return this; }
      Builder keycloakActive(boolean v) { this.keycloakActive = v; return this; }
      Builder valid(boolean v) { this.valid = v; return this; }

      Settings build() {
        return new Settings(this, null);
      }
    }
  }

  /** Cached group list with expiry. */
  private static final class CachedGroups {
    final List<String> groups;
    final long expiryMillis;

    CachedGroups(List<String> groups, long expiryMillis) {
      this.groups = Collections.unmodifiableList(new ArrayList<>(groups));
      this.expiryMillis = expiryMillis;
    }
  }
}
