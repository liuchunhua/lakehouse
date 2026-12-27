#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
"""Ranger service/policy bootstrap and read-only verification for the lakehouse stack.

Standard library only (runs inside the localhost/ranger-pdp:2.9.0 image's
/opt/venv/bin/python3). Never prints passwords or tokens.

Subcommands:
  setup   Idempotently ensure the hive-type service `lakehouse_spark` and the
          five `lh-*` policies exist (create if missing, update if present).
          `lh-analyst-mask-email` is a Masking policy (policyType=1) that
          masks the analyst email column with MASK_SHOW_FIRST_4; the retired
          `lh-analyst-deny-email` policy is removed if it still exists.
          Non-`lh-*` policies are not updated except for tightening public
          allow items in known Admin auto-generated defaults (see below);
          demo services are never modified or removed.

          Three Admin behaviors are handled explicitly:
          * Policy POST/PUT carry `?createPrincipalsIfAbsent=true` so Admin
            auto-creates missing principals (e.g. the `analyst` policy user).
          * Ranger Admin auto-creates default policies when a hive service is
            created ("all - ..." set granting spark/{OWNER}). Three of them
            share the exact resource signature of lh-admin-data/udf/url and
            make creation fail with error 3010. When that happens, setup
            deletes ONLY same-service policies whose resource signature is
            identical AND which look like Admin auto-generated defaults (name
            starting with "all - " and item users limited to spark/{OWNER}),
            then retries the create once. Any other non-lh-* policy is never
            deleted; an unidentifiable conflict aborts with an error.
          * Admin-created default policies can include allow items for group
            "public" (observed: `all - database` database create, `default
            database tables columns` create, `Information_schema database
            tables columns` select). Ranger's `_any` access marker - used by
            the Kyuubi AuthZ plugin for USE/SHOW - is allowed whenever any
            matching allow item applies, so public items make namespace
            listing/USE visible to every user. Setup rewrites public allow
            items in the known Admin default policies to admin-only; policy
            names/count and all other items are preserved.
  verify  Read-only checks: Admin API reachable, service exists with type
          hive, the five policies exist, PDP health endpoints, and PDP
          authorization decisions (plan section 9.2: P1, P3-P9 required,
          P2 optional) plus the analyst email data mask. Does not check
          Solr or audit. Exits non-zero if any required check fails.

Environment:
  RANGER_ADMIN_URL        (default http://ranger-admin:6080)
  RANGER_ADMIN_USER       (default admin)
  RANGER_ADMIN_PASSWORD   (required)
  RANGER_SERVICE_NAME     (default lakehouse_spark)
  RANGER_PDP_URL          (verify only; default http://ranger-pdp:6500)
  RANGER_PDP_CALLER       (verify only; default spark)
"""

import base64
import json
import os
import sys
import time
import urllib.error
import urllib.request

ADMIN_URL = os.environ.get("RANGER_ADMIN_URL", "http://ranger-admin:6080").rstrip("/")
ADMIN_USER = os.environ.get("RANGER_ADMIN_USER", "admin")
ADMIN_PASSWORD = os.environ.get("RANGER_ADMIN_PASSWORD", "")
SERVICE_NAME = os.environ.get("RANGER_SERVICE_NAME", "lakehouse_spark")
PDP_URL = os.environ.get("RANGER_PDP_URL", "http://ranger-pdp:6500").rstrip("/")
PDP_CALLER = os.environ.get("RANGER_PDP_CALLER", "spark")

# Admin validates the service display name (error 3050): only letters/digits/
# underscore/hyphen/space are allowed - no parentheses or periods. Per lead
# review the label is kept short: "Lakehouse Spark SQL" (no version suffix).
# (The description field accepts special characters; only displayName is strict.)
SERVICE_DISPLAY_NAME = "Lakehouse Spark SQL"
SERVICE_DESCRIPTION = "Hive-type Ranger service for Kyuubi 1.13 Spark AuthZ in remote PDP mode"

# Hive service-definition access types granted to admin (plan section 6.4).
ADMIN_ACCESSES = ["select", "update", "create", "drop", "alter",
                  "index", "lock", "all", "read", "write"]


def _log(msg):
    print("[ranger-setup] %s" % msg, flush=True)


def _res(values, recursive=False):
    """RangerPolicyResource shape (Ranger 2.9 model: values/isExcludes/isRecursive)."""
    return {"values": list(values), "isExcludes": False, "isRecursive": bool(recursive)}


def _accesses(types, is_allowed=True):
    return [{"type": t, "isAllowed": is_allowed} for t in types]


def _item(users, accesses, delegate_admin=False):
    return {
        "accesses": accesses,
        "users": list(users),
        "groups": [],
        "roles": [],
        "conditions": [],
        "delegateAdmin": bool(delegate_admin),
    }


def _mask_item(users, accesses, data_mask_type, value_expr=None, delegate_admin=False):
    item = _item(users, accesses, delegate_admin)
    info = {"dataMaskType": data_mask_type}
    if value_expr is not None:
        info["valueExpr"] = value_expr
    item["dataMaskInfo"] = info
    return item


# The five managed policies (plan section 6.4). Four are Access policies
# (policyType=0). `lh-analyst-mask-email` is a Masking policy (policyType=1):
# its `data_mask_items` populate `dataMaskPolicyItems`, while `items` and
# `deny_items` are empty. The old explicit email deny was retired because
# Ranger lets an explicit deny override a data mask.
POLICIES = [
    {
        "name": "lh-admin-data",
        "description": "Lakehouse admin full data access for database table and column",
        "resources": {
            "database": _res(["*"]),
            "table": _res(["*"]),
            "column": _res(["*"]),
        },
        "items": [_item(["admin"], _accesses(ADMIN_ACCESSES), delegate_admin=True)],
        "deny_items": [],
    },
    {
        "name": "lh-admin-udf",
        "description": "Lakehouse admin UDF and temporary function operations",
        "resources": {
            "database": _res(["*"]),
            "udf": _res(["*"]),
        },
        "items": [_item(["admin"], _accesses(ADMIN_ACCESSES), delegate_admin=True)],
        "deny_items": [],
    },
    {
        "name": "lh-admin-url",
        "description": "Lakehouse admin URL and URI operations",
        "resources": {
            "url": _res(["*"], recursive=True),
        },
        "items": [_item(["admin"], _accesses(ADMIN_ACCESSES), delegate_admin=True)],
        "deny_items": [],
    },
    {
        "name": "lh-analyst-select",
        "description": "Lakehouse analyst read-only access to the analytics namespace",
        "resources": {
            "database": _res(["analytics"]),
            "table": _res(["*"]),
            "column": _res(["*"]),
        },
        "items": [_item(["analyst"], _accesses(["select"]), delegate_admin=False)],
        "deny_items": [],
    },
    {
        "name": "lh-analyst-mask-email",
        "description": "Lakehouse analyst email column masked with MASK_SHOW_FIRST_4",
        "policy_type": 1,
        "resources": {
            "database": _res(["analytics"]),
            "table": _res(["customers"]),
            "column": _res(["email"]),
        },
        "items": [],
        "deny_items": [],
        "data_mask_items": [
            _mask_item(["analyst"], _accesses(["select"]), "MASK_SHOW_FIRST_4", delegate_admin=False)
        ],
    },
]

# Replaced by lh-analyst-mask-email on 2026-12-27. Retire the old managed
# deny policy if an existing environment still has it, otherwise the explicit
# deny would override the new mask.
RETIRED_POLICIES = ["lh-analyst-deny-email"]


class ApiError(Exception):
    pass


def _basic_auth_header():
    raw = ("%s:%s" % (ADMIN_USER, ADMIN_PASSWORD)).encode("utf-8")
    return "Basic " + base64.b64encode(raw).decode("ascii")


def http_call(method, url, body=None, headers=None, timeout=30):
    """Perform an HTTP request. Returns (status_code, parsed_json_or_None, text).

    Never raises on non-2xx; callers decide. Body is JSON-encoded when not None.
    """
    data = None
    req_headers = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            text = resp.read().decode("utf-8", "replace")
            status = resp.getcode()
    except urllib.error.HTTPError as e:
        text = e.read().decode("utf-8", "replace") if e.fp else ""
        status = e.code
    except (urllib.error.URLError, OSError) as e:
        raise ApiError("request to %s failed: %s" % (url, e))
    parsed = None
    if text:
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = None
    return status, parsed, text


def admin_get(path):
    return http_call("GET", ADMIN_URL + path, headers={"Authorization": _basic_auth_header()})


def admin_post(path, body):
    return http_call("POST", ADMIN_URL + path, body=body,
                     headers={"Authorization": _basic_auth_header()})


def admin_put(path, body):
    return http_call("PUT", ADMIN_URL + path, body=body,
                     headers={"Authorization": _basic_auth_header()})


def wait_for_admin(max_tries=30, sleep_s=5):
    """Wait until the Admin API answers an authenticated request."""
    for i in range(max_tries):
        status, _parsed, _text = admin_get("/service/public/v2/api/servicedef")
        if status == 200:
            _log("Admin API reachable at %s" % ADMIN_URL)
            return True
        if i == max_tries - 1:
            _log("ERROR: Admin API not reachable after %ds (last status %s)"
                 % (max_tries * sleep_s, status))
            return False
        time.sleep(sleep_s)
    return False


def ensure_service_def_hive():
    status, _parsed, _text = admin_get("/service/public/v2/api/servicedef/name/hive")
    if status != 200:
        _log("ERROR: hive service definition not found (status %s)" % status)
        return False
    _log("hive service definition present")
    return True


def ensure_service():
    """Create the service if missing; verify type when it exists. Returns True on success."""
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/name/%s" % SERVICE_NAME)
    if status == 200 and isinstance(parsed, dict):
        svc_type = parsed.get("type")
        if svc_type != "hive":
            _log("ERROR: service %s exists but type is %r (expected 'hive'); "
                 "refusing to change it automatically" % (SERVICE_NAME, svc_type))
            return False
        _log("service %s already exists (type=hive); reusing without config changes"
             % SERVICE_NAME)
        return True
    if status != 404:
        _log("ERROR: unexpected status %s while getting service %s" % (status, SERVICE_NAME))
        return False

    body = {
        "name": SERVICE_NAME,
        "displayName": SERVICE_DISPLAY_NAME,
        "description": SERVICE_DESCRIPTION,
        "type": "hive",
        "configs": {
            "username": "spark",
            "password": "spark",
            "jdbc.driverClassName": "org.apache.hive.jdbc.HiveDriver",
            "jdbc.url": "jdbc:hive2://kyuubi:10009/default",
            "hadoop.security.authorization": "true",
        },
    }
    status, parsed, text = admin_post("/service/public/v2/api/service", body)
    if status in (200, 201) and isinstance(parsed, dict) and parsed.get("name") == SERVICE_NAME:
        _log("service %s created (type=hive)" % SERVICE_NAME)
        return True
    _log("ERROR: failed to create service %s (status %s): %s"
         % (SERVICE_NAME, status, (text or "")[:300]))
    return False


def policy_body(spec, existing_id=None):
    body = {
        "service": SERVICE_NAME,
        "name": spec["name"],
        "policyType": spec.get("policy_type", 0),
        "policyPriority": 0,
        "description": spec["description"],
        "isAuditEnabled": True,
        "resources": spec["resources"],
        "policyItems": spec["items"],
        "denyPolicyItems": spec["deny_items"],
        "allowExceptions": [],
        "denyExceptions": [],
        "dataMaskPolicyItems": spec.get("data_mask_items", []),
        "rowFilterPolicyItems": [],
        "conditions": [],
        "options": {},
        "validitySchedules": [],
        "policyLabels": [],
        "isEnabled": True,
        "isDenyAllElse": False,
    }
    if existing_id is not None:
        body["id"] = existing_id
    return body


# Policy writes ask Admin to auto-create missing principals (verified against
# Ranger 2.9 Admin: POST /service/public/v2/api/policy?createPrincipalsIfAbsent=true
# creates the `analyst` user referenced by the policy).
CREATE_PRINCIPALS_QUERY = "createPrincipalsIfAbsent=true"

# Ranger Admin auto-creates default policies for new hive services; names look
# like "all - database, table, column" and their items only reference the
# service account user (spark) and {OWNER}. Only such policies may be removed
# automatically to resolve a 3010 duplicate-resource-signature conflict.
AUTO_DEFAULT_NAME_PREFIXES = ("all - ",)
AUTO_DEFAULT_ALLOWED_ITEM_USERS = {"spark", "{OWNER}"}

# Known Ranger 2.9.0 Admin auto-generated Hive default policies. Public allow
# items in these policies are rewritten to admin-only during setup: Ranger's
# `_any` access marker (Kyuubi USE/SHOW) succeeds when any matching allow item
# applies, so a public create/select item leaks namespace visibility and USE to
# every user even when no table privilege exists.
AUTO_DEFAULT_POLICY_NAMES = {
    "all - global",
    "all - database, table, column",
    "all - database, table",
    "all - database",
    "all - hiveservice",
    "all - database, udf",
    "all - url",
    "default database tables columns",
    "Information_schema database tables columns",
}
PUBLIC_GROUP_NAME = "public"
HARDENED_ADMIN_USER = "admin"


def _resource_signature(resources):
    """Order-independent signature of a policy resources map."""
    sig = []
    for rtype, res in (resources or {}).items():
        values = tuple(sorted(res.get("values") or []))
        sig.append((rtype, values, bool(res.get("isExcludes")), bool(res.get("isRecursive"))))
    return tuple(sorted(sig))


def _looks_like_admin_auto_default(policy):
    name = str(policy.get("name") or "")
    if not any(name.startswith(p) for p in AUTO_DEFAULT_NAME_PREFIXES):
        return False
    for item_key in ("policyItems", "denyPolicyItems"):
        for item in policy.get(item_key) or []:
            if not isinstance(item, dict):
                continue
            for user in item.get("users") or []:
                if user not in AUTO_DEFAULT_ALLOWED_ITEM_USERS:
                    return False
    return True


def _is_public_allow_item(item):
    """True for an allow item that applies to everyone (public group, or no
    users/groups/roles at all)."""
    if not isinstance(item, dict):
        return False
    groups = {str(g).strip().lower() for g in (item.get("groups") or [])
              if str(g).strip()}
    if PUBLIC_GROUP_NAME in groups:
        return True
    users = [u for u in (item.get("users") or []) if str(u).strip()]
    roles = [r for r in (item.get("roles") or []) if str(r).strip()]
    return not users and not groups and not roles


def harden_auto_default_public_items():
    """Convert public allow items in known Admin default policies to admin-only.

    Returns True when the resulting policy set has no public allow item in any
    known Admin default policy. Never deletes policies or changes resources.
    """
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy" % SERVICE_NAME)
    if status != 200 or not isinstance(parsed, list):
        _log("ERROR: cannot read policies to harden Admin defaults (status %s)" % status)
        return False

    changed_policies = 0
    changed_items = 0
    for p in parsed:
        if not isinstance(p, dict) or p.get("name") not in AUTO_DEFAULT_POLICY_NAMES:
            continue
        items = p.get("policyItems") or []
        new_items = []
        local_changes = 0
        for item in items:
            if _is_public_allow_item(item):
                hardened = dict(item)
                hardened["users"] = [HARDENED_ADMIN_USER]
                hardened["groups"] = []
                hardened["roles"] = []
                new_items.append(hardened)
                local_changes += 1
            else:
                new_items.append(item)
        if not local_changes:
            continue
        policy_id = p.get("id")
        if policy_id is None:
            _log("ERROR: Admin default policy %s has no id; refusing to modify"
                 % p.get("name"))
            return False
        body = dict(p)
        body["policyItems"] = new_items
        status, _parsed, text = admin_put(
            "/service/public/v2/api/policy/%s?%s"
            % (policy_id, CREATE_PRINCIPALS_QUERY), body)
        if status not in (200, 201):
            _log("ERROR: failed to harden Admin default policy %s (id=%s, status %s): %s"
                 % (p.get("name"), policy_id, status, (text or "")[:300]))
            return False
        changed_policies += 1
        changed_items += local_changes
        _log("hardened Admin default policy %s (id=%s): %d public allow item(s) -> admin-only"
             % (p.get("name"), policy_id, local_changes))

    # Read-back: a public allow item in a known default policy is a security
    # regression, so fail setup instead of silently continuing.
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy" % SERVICE_NAME)
    if status != 200 or not isinstance(parsed, list):
        _log("ERROR: cannot verify hardened Admin defaults (status %s)" % status)
        return False
    remaining = []
    for p in parsed:
        if not isinstance(p, dict) or p.get("name") not in AUTO_DEFAULT_POLICY_NAMES:
            continue
        if any(_is_public_allow_item(i) for i in (p.get("policyItems") or [])):
            remaining.append(p.get("name"))
    if remaining:
        _log("ERROR: public allow items remain in Admin defaults: %s"
             % ", ".join(sorted(remaining)))
        return False
    _log("admin-default hardening done: %d policy(ies), %d item(s) converted to admin-only"
         % (changed_policies, changed_items))
    return True


def find_auto_default_conflicts(policy_name, resources):
    """Same-service policies with an identical resource signature that look
    like Admin auto-generated defaults. Returns a list of policy dicts, or
    None when the policy list could not be read."""
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy" % SERVICE_NAME)
    if status != 200 or not isinstance(parsed, list):
        return None
    sig = _resource_signature(resources)
    conflicts = []
    for p in parsed:
        if not isinstance(p, dict) or p.get("name") == policy_name:
            continue
        if _resource_signature(p.get("resources")) == sig and _looks_like_admin_auto_default(p):
            conflicts.append(p)
    return conflicts


def delete_policy(policy_id):
    return http_call("DELETE", ADMIN_URL + "/service/public/v2/api/policy/%s" % policy_id,
                     headers={"Authorization": _basic_auth_header()})


def upsert_policy(spec):
    """Create or update one policy by name. Returns True on success."""
    name = spec["name"]
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy/%s" % (SERVICE_NAME, name))
    if status == 200 and isinstance(parsed, dict):
        policy_id = parsed.get("id")
        if policy_id is None:
            _log("ERROR: policy %s exists but has no id" % name)
            return False
        body = policy_body(spec, existing_id=policy_id)
        status, parsed, text = admin_put(
            "/service/public/v2/api/policy/%s?%s" % (policy_id, CREATE_PRINCIPALS_QUERY), body)
        if status in (200, 201) and isinstance(parsed, dict):
            _log("policy %s updated (id=%s)" % (name, policy_id))
            return True
        _log("ERROR: failed to update policy %s (status %s): %s"
             % (name, status, (text or "")[:300]))
        return False
    if status != 404:
        _log("ERROR: unexpected status %s while getting policy %s" % (status, name))
        return False

    body = policy_body(spec)
    status, parsed, text = admin_post(
        "/service/public/v2/api/policy?%s" % CREATE_PRINCIPALS_QUERY, body)
    if status == 400 and "3010" in (text or ""):
        # Duplicate resource signature: most likely an Admin auto-created
        # default policy ("all - ..."). Remove only identifiable auto-defaults
        # with the exact same signature, then retry once.
        conflicts = find_auto_default_conflicts(name, spec["resources"])
        if conflicts is None:
            _log("ERROR: policy %s creation hit 3010 but the service policy list "
                 "could not be read; cannot resolve conflict" % name)
            return False
        if not conflicts:
            _log("ERROR: policy %s creation hit 3010 (duplicate resource signature) "
                 "but no Admin auto-default policy with an identical signature was "
                 "found; refusing to delete unknown policies" % name)
            return False
        for c in conflicts:
            d_status, _d_parsed, d_text = delete_policy(c.get("id"))
            if d_status not in (200, 204):
                _log("ERROR: failed to delete conflicting auto-default policy %s (id=%s): %s"
                     % (c.get("name"), c.get("id"), (d_text or "")[:200]))
                return False
            _log("deleted Admin auto-default policy %s (id=%s) conflicting with %s"
                 % (c.get("name"), c.get("id"), name))
        status, parsed, text = admin_post(
            "/service/public/v2/api/policy?%s" % CREATE_PRINCIPALS_QUERY, body)
    if status in (200, 201) and isinstance(parsed, dict):
        _log("policy %s created (id=%s)" % (name, parsed.get("id")))
        return True
    _log("ERROR: failed to create policy %s (status %s): %s"
         % (name, status, (text or "")[:300]))
    return False


def do_setup():
    _log("setup start: admin=%s service=%s" % (ADMIN_URL, SERVICE_NAME))
    if not ADMIN_PASSWORD:
        _log("ERROR: RANGER_ADMIN_PASSWORD is not set")
        return 1
    if not wait_for_admin():
        return 1
    if not ensure_service_def_hive():
        return 1
    if not ensure_service():
        return 1

    created = updated = 0
    for spec in POLICIES:
        status, parsed, _text = admin_get(
            "/service/public/v2/api/service/%s/policy/%s" % (SERVICE_NAME, spec["name"]))
        existed = status == 200
        if not upsert_policy(spec):
            return 1
        if existed:
            updated += 1
        else:
            created += 1

    retired = 0
    for name in RETIRED_POLICIES:
        status, parsed, _text = admin_get(
            "/service/public/v2/api/service/%s/policy/%s" % (SERVICE_NAME, name))
        if status == 404:
            continue
        if status != 200 or not isinstance(parsed, dict) or parsed.get("id") is None:
            _log("ERROR: unexpected status %s while checking retired policy %s"
                 % (status, name))
            return 1
        d_status, _d_parsed, d_text = delete_policy(parsed.get("id"))
        if d_status not in (200, 204):
            _log("ERROR: failed to delete retired policy %s (id=%s): %s"
                 % (name, parsed.get("id"), (d_text or "")[:200]))
            return 1
        _log("retired obsolete policy %s (id=%s)" % (name, parsed.get("id")))
        retired += 1

    if not harden_auto_default_public_items():
        return 1

    # Final read-back: count managed policies present.
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy" % SERVICE_NAME)
    total = len(parsed) if isinstance(parsed, list) else -1
    lh_count = sum(1 for p in (parsed if isinstance(parsed, list) else [])
                   if isinstance(p, dict) and str(p.get("name", "")).startswith("lh-"))
    _log("setup done: created=%d updated=%d retired=%d; service now has %d policies "
         "(%d lh-* managed)" % (created, updated, retired, total, lh_count))
    return 0


# ---------------------------------------------------------------- verify

def pdp_health(path):
    status, _parsed, _text = http_call("GET", PDP_URL + path, timeout=10)
    return status


def pdp_authorize(caller_header, user_name, resource_rrn, permission,
                  sub_resources=None):
    """POST one decision request. Returns (status, parsed_response_or_None).

    caller_header: value for X-Forwarded-User, or None to send no header.
    sub_resources: optional list of child resource names for mask/row-filter
    lookups (Kyuubi asks for columns as sub-resources of their table).
    """
    resource = {"name": resource_rrn}
    if sub_resources:
        resource["subResources"] = list(sub_resources)
    body = {
        "requestId": "verify-%s" % resource_rrn.replace(":", "-").replace("/", "-"),
        "user": {"name": user_name, "groups": []},
        "access": {
            "resource": resource,
            "permissions": [permission],
        },
        "context": {"serviceName": SERVICE_NAME},
    }
    headers = {}
    if caller_header is not None:
        headers["X-Forwarded-User"] = caller_header
    status, parsed, _text = http_call("POST", PDP_URL + "/authz/v1/authorize",
                                      body=body, headers=headers, timeout=15)
    result = None
    if 200 <= status < 300 and isinstance(parsed, dict):
        result = parsed
    return status, result


class Verdict(object):
    def __init__(self):
        self.required_failures = []
        self.optional_failures = []

    def record(self, name, ok, detail, required=True):
        tag = "PASS" if ok else "FAIL"
        suffix = "" if required else " (optional)"
        print("[ranger-verify] %s%s: %s - %s" % (tag, suffix, name, detail), flush=True)
        if not ok:
            (self.required_failures if required else self.optional_failures).append(name)
        return ok


def check_static(verdict):
    ok = True
    # Admin API
    status, _parsed, _text = admin_get("/service/public/v2/api/servicedef")
    ok &= verdict.record("admin-api", status == 200,
                         "GET servicedef -> %s" % status)
    # Service exists with type hive
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/name/%s" % SERVICE_NAME)
    svc_ok = status == 200 and isinstance(parsed, dict) \
        and parsed.get("name") == SERVICE_NAME and parsed.get("type") == "hive"
    ok &= verdict.record("service-%s" % SERVICE_NAME, svc_ok,
                         "status=%s type=%r" % (status, parsed.get("type") if isinstance(parsed, dict) else None))
    # The five managed policies exist
    status, parsed, _text = admin_get(
        "/service/public/v2/api/service/%s/policy" % SERVICE_NAME)
    names = set()
    if status == 200 and isinstance(parsed, list):
        names = {p.get("name") for p in parsed if isinstance(p, dict)}
    for spec in POLICIES:
        verdict.record("policy-%s" % spec["name"], spec["name"] in names,
                       "present=%s" % (spec["name"] in names))
    for name in RETIRED_POLICIES:
        verdict.record("policy-retired-%s" % name, name not in names,
                       "present=%s" % (name in names))
    # No public allow item may remain in a known Admin default policy: `_any`
    # (Kyuubi USE/SHOW) would otherwise be allowed for every user.
    public_defaults = []
    if status == 200 and isinstance(parsed, list):
        for p in parsed:
            if (isinstance(p, dict) and p.get("name") in AUTO_DEFAULT_POLICY_NAMES
                    and any(_is_public_allow_item(i)
                            for i in (p.get("policyItems") or []))):
                public_defaults.append(p.get("name"))
    verdict.record("no-public-default-access", not public_defaults,
                   "default policies with public allow items: %s"
                   % (sorted(public_defaults) or "none"))
    # PDP health endpoints
    status = pdp_health("/health/ready")
    ok &= verdict.record("pdp-health-ready", status == 200, "GET /health/ready -> %s" % status)
    status = pdp_health("/health/live")
    ok &= verdict.record("pdp-health-live", status == 200, "GET /health/live -> %s" % status)
    return ok


# Decision cases from plan section 9.2. Required: P1, P3-P9. Optional: P2.
# P5 is now ALLOW because the analyst email column is masked, not denied; the
# separate masking check below asserts the MASK_SHOW_FIRST_4 dataMask on the column
# sub-resource (the same shape Kyuubi uses).
# Each case: (id, caller_header_or_None, body_user, resource_rrn, permission,
#             expected_kind, expected_value)
# expected_kind is one of "decision" (assert response decision field) or
# "http" (assert HTTP status code).
DECISION_CASES = [
    ("P1", PDP_CALLER, "admin", "table:analytics/customers", "select", "decision", "ALLOW"),
    ("P2", PDP_CALLER, "admin", "database:analytics", "create", "decision", "ALLOW"),
    ("P3", PDP_CALLER, "analyst", "table:analytics/customers", "select", "decision", "ALLOW"),
    ("P4", PDP_CALLER, "analyst", "column:analytics/customers/id", "select", "decision", "ALLOW"),
    ("P5", PDP_CALLER, "analyst", "column:analytics/customers/email", "select", "decision", "ALLOW"),
    ("P6", PDP_CALLER, "analyst", "table:finance/accounts", "select", "decision", "DENY"),
    ("P7", PDP_CALLER, "analyst", "table:analytics/customers", "update", "decision", "DENY"),
    ("P8", None, "analyst", "column:analytics/customers/id", "select", "http", 401),
    ("P9", "analyst", "admin", "table:analytics/customers", "select", "http", 403),
]


def run_decision_case(case):
    cid, caller, user, rrn, perm, kind, expected = case
    status, parsed = pdp_authorize(caller, user, rrn, perm)
    if kind == "http":
        return status == expected, "HTTP %s (expected %s)" % (status, expected)
    decision = parsed.get("decision") if isinstance(parsed, dict) else None
    return decision == expected, "decision=%r http=%s (expected %s)" % (decision, status, expected)


def run_mask_case():
    """Verify the analyst email column gets ALLOW + MASK_SHOW_FIRST_4 via a column
    sub-resource lookup (the request shape Kyuubi's AuthZ plugin uses)."""
    status, parsed = pdp_authorize(
        PDP_CALLER, "analyst", "table:analytics/customers", "select", ["column:email"])
    decision = parsed.get("decision") if isinstance(parsed, dict) else None
    permissions = (parsed.get("permissions") or {}) if isinstance(parsed, dict) else {}
    select_perm = permissions.get("select") or {}
    sub = (select_perm.get("subResources") or {}).get("column:email") or {}
    data_mask = sub.get("dataMask") or {}
    mask_type = data_mask.get("maskType")
    sub_decision = (sub.get("access") or {}).get("decision")
    ok = (status == 200 and decision == "ALLOW" and sub_decision == "ALLOW"
          and mask_type == "MASK_SHOW_FIRST_4")
    detail = ("http=%s decision=%r subDecision=%r maskType=%r "
              "(expected ALLOW/ALLOW/MASK_SHOW_FIRST_4)" % (status, decision, sub_decision, mask_type))
    return ok, detail


def check_decisions(verdict, max_rounds=12, sleep_s=5):
    """Run all decision cases; retry until all required ones match (the PDP may
    still be downloading policies right after startup). P2 is optional and its
    result never affects the exit code. The email mask check is required."""
    for attempt in range(1, max_rounds + 1):
        all_required_ok = True
        results = []
        for case in DECISION_CASES:
            ok, detail = run_decision_case(case)
            results.append((case, ok, detail))
            if not ok and case[0] != "P2":
                all_required_ok = False
        mask_ok, mask_detail = run_mask_case()
        if not mask_ok:
            all_required_ok = False
        if all_required_ok:
            for case, ok, detail in results:
                verdict.record("decision-%s" % case[0], ok, detail,
                               required=(case[0] != "P2"))
            verdict.record("masking-analyst-email", mask_ok, mask_detail)
            return True
        if attempt < max_rounds:
            _log("decision cases not settled yet (attempt %d/%d); retrying in %ds "
                 "(PDP may still be syncing policies)" % (attempt, max_rounds, sleep_s))
            time.sleep(sleep_s)
    # Final round: record whatever we observed.
    for case, ok, detail in results:
        verdict.record("decision-%s" % case[0], ok, detail, required=(case[0] != "P2"))
    verdict.record("masking-analyst-email", mask_ok, mask_detail)
    return False


def do_verify():
    _log("verify start: admin=%s pdp=%s service=%s caller=%s"
         % (ADMIN_URL, PDP_URL, SERVICE_NAME, PDP_CALLER))
    if not ADMIN_PASSWORD:
        _log("ERROR: RANGER_ADMIN_PASSWORD is not set")
        return 1
    verdict = Verdict()
    check_static(verdict)
    check_decisions(verdict)

    total_required = len(verdict.required_failures)
    if total_required:
        _log("verify FAILED: %d required check(s) failed: %s"
             % (total_required, ", ".join(verdict.required_failures)))
        return 1
    if verdict.optional_failures:
        _log("verify PASSED with %d optional check(s) failed: %s"
             % (len(verdict.optional_failures), ", ".join(verdict.optional_failures)))
    else:
        _log("verify PASSED: all required checks passed")
    return 0


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ("setup", "verify"):
        print("usage: ranger-setup.py {setup|verify}", file=sys.stderr)
        return 2
    if sys.argv[1] == "setup":
        return do_setup()
    return do_verify()


if __name__ == "__main__":
    sys.exit(main())
