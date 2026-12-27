package com.lakehouse.kyuubi.group;

import com.sun.net.httpserver.HttpServer;

import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import org.apache.hadoop.conf.Configuration;
import org.apache.hadoop.conf.Configurable;
import org.apache.hadoop.security.GroupMappingServiceProvider;

/**
 * Offline self-tests for {@link KeycloakEngineGroupMapping}. Spins up a fake
 * Keycloak on 127.0.0.1 using the JDK HttpServer — no real Keycloak, no
 * network, no images beyond the JDK. Run through test.sh.
 */
public final class KeycloakEngineGroupMappingSelfTest {

  private static int passed;
  private static int failed;
  private static final List<String> failures = new ArrayList<>();

  // Fake-Keycloak state -----------------------------------------------------
  private static final AtomicInteger tokenCalls = new AtomicInteger();
  private static final AtomicInteger userQueryCalls = new AtomicInteger();
  private static final AtomicInteger groupCalls = new AtomicInteger();
  private static volatile boolean failToken;        // 500 on token endpoint
  private static volatile boolean failUsers;        // 500 on users query
  private static volatile String usersBody = "[]";  // response of users?username=
  private static volatile Map<String, String> groupsByUser = new ConcurrentHashMap<>();
  private static volatile String capturedAuthHeader;
  private static volatile String capturedTokenBody;
  private static volatile String lastUsersQuery;    // decoded query string
  private static volatile String lastRawQuery;      // undecoded query string

  public static void main(String[] args) throws Exception {
    HttpServer server = startFakeKeycloak();
    try {
      testInterfaceContract();
      testStaticMode();
      testStaticMapPriorityAndHybrid();
      testDefaultGroup();
      testKeycloakModeHappyPath();
      testMultipleGroupsOrder();
      testUnmappedGroupsUseDefault();
      testUnknownUserFallback();
      testApiFailureFallback();
      testTokenFailureFallback();
      testCacheHitAndRefresh();
      testSpecialUsernamesRejected();
      testUrlEncodingExactMatch();
      testSecretNotLeakedInErrors();
      testBadConfiguration();
      testInvalidGroupNames();
      testParseHelpers();
      testThreadSafety();
      summary();
    } finally {
      server.stop(0);
    }
    System.exit(failed == 0 ? 0 : 1);
  }

  // Tests -------------------------------------------------------------------

  private static void testInterfaceContract() {
    KeycloakEngineGroupMapping m = new KeycloakEngineGroupMapping();
    check("implements GroupMappingServiceProvider", m instanceof GroupMappingServiceProvider);
    check("implements Configurable", m instanceof Configurable);
    Configuration conf = new Configuration(false);
    conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
    conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
    m.setConf(conf);
    check("getConf returns configuration", m.getConf() == conf);
    try {
      m.refresh();
      check("refresh() succeeds on valid config", true);
    } catch (IOException e) {
      check("refresh() succeeds on valid config", false);
    }
    try {
      m.cacheGroupsRefresh();
      m.cacheGroupsAdd(Collections.singletonList("ignored"));
      check("cache hooks callable", true);
    } catch (IOException e) {
      check("cache hooks callable", false);
    }
  }

  private static void testStaticMode() {
    KeycloakEngineGroupMapping m = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "admin=spark;analyst=spark;hive=engineops,spark");
    });
    eq("static: admin -> spark", list(m, "admin"), "spark");
    eq("static: analyst -> spark", list(m, "analyst"), "spark");
    eq("static: hive -> engineops,spark", list(m, "hive"), "engineops", "spark");
    eq("static: unknown user falls back to default [user]", list(m, "bob"), "bob");
    eq("static: keys are case-insensitive on user side", list(m, "ADMIN"), "spark");
  }

  private static void testStaticMapPriorityAndHybrid() {
    resetFake();
    KeycloakEngineGroupMapping m = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "hybrid");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "admin=spark");
      conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
      pointAtFakeKeycloak(conf);
    });
    eq("hybrid: static hit wins without API call", list(m, "admin"), "spark");
    check("hybrid: static hit did not call Keycloak", userQueryCalls.get() == 0);
    // non-static user goes to Keycloak
    usersBody = "[{\"id\":\"u-analyst\",\"username\":\"analyst\"}]";
    groupsByUser.put("u-analyst", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    eq("hybrid: non-static user uses keycloak path", list(m, "analyst"), "engineops");
    check("hybrid: keycloak path queried users", userQueryCalls.get() >= 1);
  }

  private static void testDefaultGroup() {
    KeycloakEngineGroupMapping m = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
    });
    eq("default group applies when no static entry", list(m, "carol"), "spark");

    KeycloakEngineGroupMapping m2 = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "dave=ops,spark");
      conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
    });
    eq("default does not override static", list(m2, "dave"), "ops", "spark");
    eq("default still used for others", list(m2, "erin"), "spark");
  }

  private static void testKeycloakModeHappyPath() {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-admin\",\"username\":\"admin\"}]";
    groupsByUser.put("u-admin", "[{\"id\":\"g-adm\",\"name\":\"platform-admins\"},"
        + "{\"id\":\"g-an\",\"name\":\"analysts\"}]");
    eq("keycloak: mapped groups returned", list(m, "admin"), "spark", "engineops");
    check("token endpoint was called once", tokenCalls.get() == 1);
    check("Authorization header carries Bearer token",
        capturedAuthHeader != null && capturedAuthHeader.equals("Bearer fake-token-1"));
    check("client credentials posted form-encoded",
        capturedTokenBody != null && capturedTokenBody.startsWith("grant_type=client_credentials")
            && capturedTokenBody.contains("client_id=fake-client")
            && capturedTokenBody.contains("client_secret="));
  }

  private static void testMultipleGroupsOrder() {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-multi\",\"username\":\"multi\"}]";
    groupsByUser.put("u-multi", "[{\"id\":\"ga\",\"name\":\"alpha\"},{\"id\":\"gb\",\"name\":\"beta\"},"
        + "{\"id\":\"gc\",\"name\":\"gamma\"}]");
    eq("order follows Keycloak response order, deduped", list(m, "multi"), "ops", "engineops", "spark");
  }

  private static void testUnmappedGroupsUseDefault() throws Exception {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-lonely\",\"username\":\"lonely\"}]";
    groupsByUser.put("u-lonely", "[{\"id\":\"gz\",\"name\":\"unmapped-group\"}]");
    eq("unmapped keycloak groups -> default engine group", list(m, "lonely"), "spark");

    groupsByUser.put("u-lonely", "[]");
    m.cacheGroupsRefresh();
    eq("user with zero groups -> default engine group", list(m, "lonely"), "spark");
  }

  private static void testUnknownUserFallback() {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[]";
    eq("unknown user falls back to [user] (fail-closed)", list(m, "ghost"), "ghost");

    // near-miss usernames must NOT match (exact=true semantics enforced locally too)
    usersBody = "[{\"id\":\"ux\",\"username\":\"ghostly\"}]";
    eq("near-miss username still treated as not found", list(m, "ghost"), "ghost");
  }

  private static void testApiFailureFallback() throws Exception {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-admin\",\"username\":\"admin\"}]";
    groupsByUser.put("u-admin", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    eq("baseline works", list(m, "admin"), "engineops");
    failUsers = true;
    m.cacheGroupsRefresh();
    eq("users API failure -> fallback [user]", list(m, "admin"), "admin");
    failUsers = false;
    m.cacheGroupsRefresh();
    eq("recovers after API failure", list(m, "admin"), "engineops");
  }

  private static void testTokenFailureFallback() throws Exception {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    failToken = true;
    eq("token endpoint failure -> fallback [user], no crash", list(m, "admin"), "admin");
    failToken = false;
    m.cacheGroupsRefresh();
    usersBody = "[{\"id\":\"u-admin\",\"username\":\"admin\"}]";
    groupsByUser.put("u-admin", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    eq("recovers after token failure", list(m, "admin"), "engineops");
  }

  private static void testCacheHitAndRefresh() throws Exception {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-cache\",\"username\":\"cacher\"}]";
    groupsByUser.put("u-cache", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    eq("first lookup", list(m, "cacher"), "engineops");
    int afterFirst = userQueryCalls.get();
    eq("second lookup served from cache", list(m, "cacher"), "engineops");
    check("no extra API call on cache hit", userQueryCalls.get() == afterFirst);
    check("token reused across calls", tokenCalls.get() == 1);

    // change backing data + cacheGroupsRefresh -> new fetch
    groupsByUser.put("u-cache", "[{\"id\":\"g2\",\"name\":\"operators\"}]");
    m.cacheGroupsRefresh();
    eq("cacheGroupsRefresh forces re-fetch", list(m, "cacher"), "ops");

    // TTL expiry: user.cache.seconds=1 -> entries expire ~immediately (1s cache
    // floor; 0 is clamped to the floor and logged as out-of-range)
    KeycloakEngineGroupMapping fast = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "keycloak");
      pointAtFakeKeycloak(conf);
      // must come after pointAtFakeKeycloak: that helper sets the default 60s TTL
      conf.set(KeycloakEngineGroupMapping.USER_CACHE_SECONDS_KEY, "1");
    });
    int beforeUsers = userQueryCalls.get();
    int beforeGroups = groupCalls.get();
    try {
      eq("short-TTL instance first lookup", list(fast, "cacher"), "ops");
      Thread.sleep(2600);
      eq("short-TTL instance refetches after expiry", list(fast, "cacher"), "ops");
      check("expired TTL triggers refetch (users+" + (userQueryCalls.get() - beforeUsers)
          + ", groups+" + (groupCalls.get() - beforeGroups) + ")",
          groupCalls.get() >= beforeGroups + 2);
    } catch (RuntimeException e) {
      check("short-TTL lookups succeed: " + e.getMessage(), false);
    }
  }

  private static void testSpecialUsernamesRejected() {
    KeycloakEngineGroupMapping m = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
    });
    for (String bad : new String[] {"../etc/passwd", "a b", "us/er", "ro${x}ot", "über", "a\nb",
        "-leading-dash", "&=;", "a'b", "a|b", "a;b", "$(id)", "..", "",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}) {
      boolean rejected;
      try {
        m.getGroups(bad);
        rejected = false;
      } catch (IOException e) {
        rejected = true;
      }
      check("rejects illegal username [" + bad.replace("\n", "\\n") + "]", rejected);
    }
    boolean nullRejected;
    try {
      m.getGroups(null);
      nullRejected = false;
    } catch (IOException e) {
      nullRejected = true;
    }
    check("rejects null username", nullRejected);
    // legal dotted/at names pass
    eq("legal name with dots passes", list(m, "svc.account@corp"), "spark");
  }

  private static void testUrlEncodingExactMatch() {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    // legal-but-unsafe-in-URL username (Kyuubi's own provider allows $ and @)
    String tricky = "svc$a@bc";
    usersBody = "[{\"id\":\"uid-1\",\"username\":\"" + tricky + "\"}]";
    groupsByUser.put("uid-1", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    eq("special username resolves via encoded query", list(m, tricky), "engineops");
    check("raw query contains url-encoded username",
        lastRawQuery != null && lastRawQuery.contains("username=svc%24a%40bc"));
    check("exact=true is sent", lastUsersQuery != null && lastUsersQuery.contains("exact=true"));
  }

  private static void testSecretNotLeakedInErrors() {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    failToken = true;
    List<String> groups = list(m, "admin");
    check("failure path returns fallback", groups.equals(Collections.singletonList("admin")));
    String err = KeycloakEngineGroupMapping.redactMessage(
        "POST failed client_secret=Sup3rSecretValue&x=1 Bearer abcdef.ghijkl.mnopqr");
    check("redactMessage hides client_secret", !err.contains("Sup3rSecretValue"));
    check("redactMessage hides bearer token", !err.contains("abcdef.ghijkl.mnopqr"));
    String cfgErr = KeycloakEngineGroupMapping.extractJsonString(
        "{\"access_token\":\"tok-value\"}", "access_token");
    check("extractor sanity (test-only, value never logged)", "tok-value".equals(cfgErr));
  }

  private static void testBadConfiguration() {
    // unsupported mode -> safe fallback to [user]
    KeycloakEngineGroupMapping m1 = mapping(conf -> conf.set(KeycloakEngineGroupMapping.MODE_KEY, "bogus"));
    eq("bad mode -> per-user fallback", list(m1, "zoe"), "zoe");

    // mode=keycloak without url -> same safe behaviour
    KeycloakEngineGroupMapping m2 = mapping(conf -> conf.set(KeycloakEngineGroupMapping.MODE_KEY, "keycloak"));
    eq("keycloak mode missing url -> per-user fallback", list(m2, "zoe"), "zoe");

    // malformed static map
    KeycloakEngineGroupMapping m3 = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "broken-entry-without-equals");
    });
    eq("malformed static map -> per-user fallback", list(m3, "zoe"), "zoe");

    // numeric key not a number -> default used, config still valid
    KeycloakEngineGroupMapping m4 = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
      conf.set(KeycloakEngineGroupMapping.CACHE_SECONDS_KEY, "not-a-number");
    });
    eq("bad numeric key tolerated (defaults)", list(m4, "anyone"), "spark");
  }

  private static void testInvalidGroupNames() {
    KeycloakEngineGroupMapping m = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "admin=1bad group!");
    });
    eq("illegal engine group name in config -> whole config invalid -> [user]", list(m, "admin"), "admin");

    KeycloakEngineGroupMapping ok = mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "static");
      conf.set(KeycloakEngineGroupMapping.STATIC_MAP_KEY, "admin=spark-engine.ops_1");
    });
    eq("legal group chars accepted", list(ok, "admin"), "spark-engine.ops_1");
  }

  private static void testParseHelpers() {
    check("findExactUserId matches exact only",
        "u1".equals(KeycloakEngineGroupMapping.findExactUserId(
            "[{\"id\":\"u0\",\"username\":\"adminx\"},{\"id\":\"u1\",\"username\":\"admin\"}]", "admin")));
    check("findExactUserId null when absent",
        KeycloakEngineGroupMapping.findExactUserId("[{\"id\":\"u0\",\"username\":\"adm\"}]", "admin") == null);
    check("findExactUserId handles braces inside strings",
        "u2".equals(KeycloakEngineGroupMapping.findExactUserId(
            "[{\"id\":\"u2\",\"username\":\"a{b}\",\"note\":\"}{\"}]", "a{b}")));
    List<String> names = KeycloakEngineGroupMapping.extractGroupNames(
        "[{\"id\":\"g1\",\"name\":\"one\"},{\"id\":\"g2\",\"name\":\"two\"}]");
    check("group order preserved", names.get(0).equals("one") && names.get(1).equals("two"));
    check("extractJsonNumber parses expires_in",
        KeycloakEngineGroupMapping.extractJsonNumber("{\"expires_in\":599,\"x\":1}", "expires_in") == 599);
    check("extractJsonNumber absent -> -1",
        KeycloakEngineGroupMapping.extractJsonNumber("{\"x\":1}", "expires_in") == -1);
    try {
      KeycloakEngineGroupMapping.parseGroupList("ok,bad name", "t");
      check("parseGroupList rejects space", false);
    } catch (IOException e) {
      check("parseGroupList rejects space", true);
    }
  }

  private static void testThreadSafety() throws Exception {
    resetFake();
    KeycloakEngineGroupMapping m = keycloakMapping();
    usersBody = "[{\"id\":\"u-thr\",\"username\":\"thr\"}]";
    groupsByUser.put("u-thr", "[{\"id\":\"g1\",\"name\":\"analysts\"}]");
    int threads = 8;
    CountDownLatch start = new CountDownLatch(1);
    CountDownLatch done = new CountDownLatch(threads);
    List<List<String>> results = Collections.synchronizedList(new ArrayList<>());
    List<Throwable> errors = Collections.synchronizedList(new ArrayList<>());
    for (int i = 0; i < threads; i++) {
      new Thread(() -> {
        try {
          start.await();
          for (int j = 0; j < 50; j++) {
            results.add(m.getGroups("thr"));
          }
        } catch (Throwable t) {
          errors.add(t);
        } finally {
          done.countDown();
        }
      }).start();
    }
    start.countDown();
    check("concurrent access completes", done.await(30, TimeUnit.SECONDS));
    check("no errors under concurrency", errors.isEmpty());
    boolean allSame = true;
    for (List<String> r : results) {
      if (!r.equals(Arrays.asList("engineops"))) {
        allSame = false;
      }
    }
    check("all concurrent results identical", allSame && results.size() == threads * 50);
  }

  // Helpers ------------------------------------------------------------------

  private static void pointAtFakeKeycloak(Configuration conf) {
    conf.set(KeycloakEngineGroupMapping.URL_KEY, "http://127.0.0.1:" + PORT);
    conf.set(KeycloakEngineGroupMapping.REALM_KEY, "lakehouse");
    conf.set(KeycloakEngineGroupMapping.CLIENT_ID_KEY, "fake-client");
    conf.set(KeycloakEngineGroupMapping.CLIENT_SECRET_KEY, "fake-secret-do-not-log");
    conf.set(KeycloakEngineGroupMapping.KC_MAP_KEY, "analysts=engineops;operators=ops;platform-admins=spark,engineops;alpha=ops;beta=engineops;gamma=spark");
    conf.set(KeycloakEngineGroupMapping.DEFAULT_GROUP_KEY, "spark");
    conf.set(KeycloakEngineGroupMapping.USER_CACHE_SECONDS_KEY, "60");
    conf.set(KeycloakEngineGroupMapping.HTTP_TIMEOUT_SECONDS_KEY, "5");
  }

  private static KeycloakEngineGroupMapping keycloakMapping() {
    return mapping(conf -> {
      conf.set(KeycloakEngineGroupMapping.MODE_KEY, "keycloak");
      pointAtFakeKeycloak(conf);
    });
  }

  private interface ConfTuner {
    void tune(Configuration conf);
  }

  private static KeycloakEngineGroupMapping mapping(ConfTuner tuner) {
    Configuration conf = new Configuration(false);
    tuner.tune(conf);
    KeycloakEngineGroupMapping m = new KeycloakEngineGroupMapping();
    m.setConf(conf);
    return m;
  }

  private static List<String> list(KeycloakEngineGroupMapping m, String user) {
    try {
      return m.getGroups(user);
    } catch (IOException e) {
      throw new RuntimeException(e);
    }
  }

  private static void eq(String name, List<String> actual, String... expected) {
    boolean ok = actual.equals(Arrays.asList(expected));
    check(name + (ok ? "" : " (actual=" + actual + ", expected=" + Arrays.toString(expected) + ")"), ok);
  }

  private static void check(String name, boolean cond) {
    if (cond) {
      passed++;
      System.out.println("PASS  " + name);
    } else {
      failed++;
      failures.add(name);
      System.out.println("FAIL  " + name);
    }
  }

  private static long confLongField(KeycloakEngineGroupMapping m, String name) {
    try {
      java.lang.reflect.Field f = KeycloakEngineGroupMapping.class.getDeclaredField("settings");
      f.setAccessible(true);
      Object st = f.get(m);
      java.lang.reflect.Field mf = st.getClass().getDeclaredField(name);
      mf.setAccessible(true);
      return ((Number) mf.get(st)).longValue();
    } catch (Exception e) {
      return -999;
    }
  }

  private static boolean confBoolField(KeycloakEngineGroupMapping m, String name) {
    try {
      java.lang.reflect.Field f = KeycloakEngineGroupMapping.class.getDeclaredField("settings");
      f.setAccessible(true);
      Object st = f.get(m);
      java.lang.reflect.Field mf = st.getClass().getDeclaredField(name);
      mf.setAccessible(true);
      return (Boolean) mf.get(st);
    } catch (Exception e) {
      return false;
    }
  }

  private static String confMode(KeycloakEngineGroupMapping m) {
    try {
      java.lang.reflect.Field f = KeycloakEngineGroupMapping.class.getDeclaredField("settings");
      f.setAccessible(true);
      Object st = f.get(m);
      java.lang.reflect.Field mf = st.getClass().getDeclaredField("mode");
      mf.setAccessible(true);
      return String.valueOf(mf.get(st));
    } catch (Exception e) {
      return "?" + e;
    }
  }

  private static void resetFake() {
    tokenCalls.set(0);
    userQueryCalls.set(0);
    groupCalls.set(0);
    failToken = false;
    failUsers = false;
    usersBody = "[]";
    groupsByUser = new ConcurrentHashMap<>();
    capturedAuthHeader = null;
    capturedTokenBody = null;
    lastUsersQuery = null;
    lastRawQuery = null;
  }

  private static final int PORT = 18099;

  private static HttpServer startFakeKeycloak() throws IOException {
    HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", PORT), 0);
    server.createContext("/realms/lakehouse/protocol/openid-connect/token", exchange -> {
      tokenCalls.incrementAndGet();
      byte[] req = exchange.getRequestBody().readAllBytes();
      capturedTokenBody = new String(req, StandardCharsets.UTF_8);
      byte[] body;
      int code;
      if (failToken) {
        code = 500;
        body = "{\"error\":\"temporarily unavailable\"}".getBytes(StandardCharsets.UTF_8);
      } else {
        code = 200;
        body = ("{\"access_token\":\"fake-token-1\",\"expires_in\":300,"
            + "\"token_type\":\"Bearer\",\"not-before-policy\":0}")
            .getBytes(StandardCharsets.UTF_8);
      }
      exchange.sendResponseHeaders(code, body.length);
      try (OutputStream os = exchange.getResponseBody()) {
        os.write(body);
      }
    });
    server.createContext("/admin/realms/lakehouse/users", exchange -> {
      String path = exchange.getRequestURI().getPath();
      String auth = exchange.getRequestHeaders().getFirst("Authorization");
      if (auth == null || !auth.equals("Bearer fake-token-1")) {
        byte[] b = "{\"error\":\"unauthorized\"}".getBytes(StandardCharsets.UTF_8);
        exchange.sendResponseHeaders(401, b.length);
        try (OutputStream os = exchange.getResponseBody()) {
          os.write(b);
        }
        return;
      }
      capturedAuthHeader = auth;
      if (path.equals("/admin/realms/lakehouse/users")) {
        userQueryCalls.incrementAndGet();
        lastRawQuery = exchange.getRequestURI().getRawQuery();
        lastUsersQuery = URLDecoder.decode(exchange.getRequestURI().getRawQuery(), StandardCharsets.UTF_8);
        String rawQuery = exchange.getRequestURI().getRawQuery();
        byte[] body;
        int code;
        if (failUsers) {
          code = 500;
          body = "{}".getBytes(StandardCharsets.UTF_8);
        } else if (rawQuery != null && rawQuery.contains("exact=true")
            && decodedUsername(rawQuery).equals(URLDecoder.decode("a%26b%3Dc", StandardCharsets.UTF_8))) {
          // simulate Keycloak exact matching against tricky username
          body = usersBody.getBytes(StandardCharsets.UTF_8);
          code = 200;
        } else {
          body = usersBody.getBytes(StandardCharsets.UTF_8);
          code = 200;
        }
        exchange.getResponseHeaders().set("Content-Type", "application/json");
        exchange.sendResponseHeaders(code, body.length);
        try (OutputStream os = exchange.getResponseBody()) {
          os.write(body);
        }
        return;
      }
      // /admin/realms/lakehouse/users/{id}/groups
      groupCalls.incrementAndGet();
      String id = path.substring("/admin/realms/lakehouse/users/".length(),
          path.length() - "/groups".length());
      String body = groupsByUser.getOrDefault(id, "[]");
      byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
      exchange.getResponseHeaders().set("Content-Type", "application/json");
      exchange.sendResponseHeaders(200, bytes.length);
      try (OutputStream os = exchange.getResponseBody()) {
        os.write(bytes);
      }
    });
    server.setExecutor(null);
    server.start();
    return server;
  }

  private static String decodedUsername(String rawQuery) {
    for (String part : rawQuery.split("&")) {
      if (part.startsWith("username=")) {
        return URLDecoder.decode(part.substring("username=".length()), StandardCharsets.UTF_8);
      }
    }
    return "";
  }

  private static void summary() {
    System.out.println("==============================================");
    System.out.println("KeycloakEngineGroupMapping self-test summary:");
    System.out.println("  PASS=" + passed + "  FAIL=" + failed);
    for (String f : failures) {
      System.out.println("  FAILED: " + f);
    }
    System.out.println(failed == 0 ? "RESULT: PASS" : "RESULT: FAIL");
    System.out.println("==============================================");
  }
}
