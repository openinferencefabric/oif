#!/usr/bin/env python3
"""Small Run:ai REST client for oif (standard library only).

Credentials come from the environment (RUNAI_URL, RUNAI_USER, RUNAI_PASSWORD, RUNAI_CA); tokens and passwords are
never printed. Commands:
  check                                  log in and print the clusters
  nodes                                  print each node with its GPU type and count as Run:ai sees them
  project NAME GPU_DESERVED GPU_LIMIT    create the project if missing (GPU_LIMIT -1 = no limit; quota in node pool
                                         "default"), print its namespace
  project-pools NAME POOL=GPUS...        create the project if missing with a GPU quota per node pool, print its namespace
  node-pool NAME LABEL_KEY LABEL_VALUE   create the node pool if missing (nodes with that label) and wait until it is Ready
  pools                                  print each node pool: name, phase, nodes and GPU count
  departments                            print each department's default node pool order
  pool-order POOL...                     make POOL... the departments' default node pool order (projects without an
                                         order of their own inherit it), print each department's order
  pool-policy POOL...                    make POOL... the default node pools of each workload type's cluster-scope
                                         policy (UI, CLI and API submissions in every department, also later ones)
  pool-policies                          print each workload type's cluster-scope default node pools (- when unset)
  admin EMAIL                            make EMAIL a System administrator with the password in RUNAI_NEW_PASSWORD
  template FILE                          create or update the workload template in FILE (JSON)
  templates                              list the workload templates (name, kind)
  template-delete NAME                   delete the workload template NAME, if there is one
  workloads                              list the workloads as Run:ai shows them: name, type, phase, project
  compute-presets FILE KIND...           create or update the compute presets in FILE whose vendor is one of KIND
                                         (nvidia, amd, amd-fractions), delete oif's presets of the other kinds
  telemetry TYPE                         the cluster's node telemetry TYPE as the Overview reads it (ALLOCATED_GPUS,
                                         TOTAL_GPUS, FREE_GPUS, ...): the sum of its values, or "none" when it has none
  network-topology NAME POOLS LEVEL...   create the network topology NAME with these node-label levels (top first;
                                         recreated when its levels differ), link it to the node pools POOLS (comma
                                         separated) and wait until it is Ready; Run:ai's agent writes it as KAI Topology NAME
  network-topologies                     print each network topology: name, source, phase, levels, node pools
  network-topology-delete NAME           unlink NAME from its node pools and delete it, if there is one
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

URL = os.environ["RUNAI_URL"].rstrip("/")
CTX = ssl.create_default_context(cafile=os.environ.get("RUNAI_CA") or None)


def call(method: str, path: str, body: dict | None = None, token: str | None = None) -> tuple[int, object]:
    req = urllib.request.Request(URL + path, method=method, data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, raw.decode(errors="replace")[:300]


def login() -> str:
    base = {"grantType": "password", "username": os.environ["RUNAI_USER"], "password": os.environ["RUNAI_PASSWORD"]}
    tried = []
    for extra in ({}, {"clientID": "runai"}, {"clientID": "cli"}):
        status, out = call("POST", "/api/v1/token", {**base, **extra})
        if status == 200 and isinstance(out, dict) and out.get("accessToken"):
            return out["accessToken"]
        tried.append(f"{extra or 'no clientID'}: HTTP {status}")
    sys.exit("login failed (" + "; ".join(tried) + ")")


def clusters(token: str) -> list:
    status, out = call("GET", "/api/v1/clusters", token=token)
    if status != 200:
        sys.exit(f"GET /api/v1/clusters: HTTP {status} {out}")
    return out


def node_pool(token: str, cluster: str, name: str) -> dict:
    """The node pool's id and name (projects reference node pools by id)."""
    for path in (f"/api/v1/node-pools?filterBy=clusterId=={cluster}", "/api/v1/node-pools"):
        status, out = call("GET", path, token=token)
        if status == 200:
            pools = out
            if isinstance(out, dict):   # the list sits under a key ("nodepools", "nodePools", ...): take the list of objects
                pools = next((v for v in out.values() if isinstance(v, list) and v and isinstance(v[0], dict)), [])
                if not pools:
                    print(f"node pools: no list in response keys {sorted(out)}", file=sys.stderr)
            for p in pools or []:
                if p.get("name") == name and (not p.get("clusterId") or p.get("clusterId") == cluster):
                    return {"id": str(p["id"]), "name": p["name"]}
    sys.exit(f"node pool {name} not found (GET /api/v1/node-pools: HTTP {status})")


def all_pools(token: str) -> list:
    status, out = call("GET", "/api/v1/node-pools", token=token)
    if status != 200:
        sys.exit(f"GET node-pools: HTTP {status} {out}")
    if isinstance(out, dict):   # the list sits under a key ("nodePools", ...)
        out = next((v for v in out.values() if isinstance(v, list)), [])
    return out


def create_node_pool(token: str, name: str, key: str, value: str) -> None:
    """A node pool is a node label: every node with key=value belongs to it."""
    cl = clusters(token)
    if not cl:
        sys.exit("no Run:ai cluster registered")
    if not any(p.get("name") == name for p in all_pools(token)):
        body = {"name": name, "labelKey": key, "labelValue": value, "clusterId": cl[0]["uuid"]}
        status, out = call("POST", "/api/v1/node-pools", body, token)
        if status not in (200, 201, 202):
            sys.exit(f"create node pool {name}: HTTP {status} {out}")
    for _ in range(60):   # Creating -> Ready once the cluster has synced it and found its nodes
        p = next((x for x in all_pools(token) if x.get("name") == name), {})
        if p.get("phase") == "Ready":
            print(f"node pool {name} ({key}={value}) Ready")
            return
        time.sleep(5)
    sys.exit(f"node pool {name} is not Ready after 5 min (phase {p.get('phase')}: {p.get('phaseMessage', '')})")


def pools(token: str) -> None:
    """Print each node pool: name, phase, its nodes and their GPUs as Run:ai counts them (the count last, for scripts)."""
    status, out = call("GET", "/api/v1/nodes", token=token)
    gpus = {n.get("name"): (n.get("gpuInfo") or {}).get("gpuCount", 0) for n in (out.get("nodes", []) if status == 200 else [])}
    for p in all_pools(token):
        members = (p.get("status") or {}).get("nodes") or []
        print(f"{p.get('name')} phase={p.get('phase')} nodes={','.join(members) or '-'} gpus {sum(gpus.get(n, 0) for n in members)}")


def project(token: str, name: str, quotas: dict) -> None:
    """quotas: node pool name -> (deserved, limit); limit -1 or equal to deserved sends no limit."""
    status, out = call("GET", "/api/v1/org-unit/projects", token=token)
    if status != 200:
        sys.exit(f"GET projects: HTTP {status} {out}")
    found = [p for p in out.get("projects", []) if p.get("name") == name]
    if not found:
        cl = clusters(token)
        if not cl:
            sys.exit("no Run:ai cluster registered")
        # with Run:ai's over-quota feature off (the default) the quota is a hard limit and the API rejects
        # over-quota weights; a limit is only sent when it differs from the quota
        resources = []
        for pool_name, (deserved, limit) in quotas.items():
            gpu = {"deserved": deserved}
            if 0 <= limit != deserved:
                gpu["limit"] = limit
            pool = node_pool(token, cl[0]["uuid"], pool_name)
            resources.append({"nodePool": {"id": pool["id"], "name": pool["name"]}, "gpu": gpu})
        body = {"name": name, "clusterId": cl[0]["uuid"], "resources": resources}
        status, out = call("POST", "/api/v1/org-unit/projects", body, token)
        if status not in (200, 201, 202):
            sys.exit(f"create project {name}: HTTP {status} {out}")
        found = [out]
    for _ in range(60):   # the namespace appears once the cluster has synced the project
        status, out = call("GET", "/api/v1/org-unit/projects", token=token)
        p = next((x for x in out.get("projects", []) if x.get("name") == name), {})
        ns = (p.get("status") or {}).get("namespace")
        if ns:
            print(ns)
            return
        time.sleep(5)
    sys.exit(f"project {name} has no namespace after 5 min")


def try_login(user: str, password: str) -> str | None:
    status, out = call("POST", "/api/v1/token", {"grantType": "password", "username": user, "password": password})
    return out["accessToken"] if status == 200 and isinstance(out, dict) and out.get("accessToken") else None


def admin(token: str, email: str) -> None:
    """Make EMAIL a local System administrator of the whole tenant with the password in RUNAI_NEW_PASSWORD."""
    new = os.environ["RUNAI_NEW_PASSWORD"]
    status, users = call("GET", "/api/v1/users", token=token)
    if status != 200:
        sys.exit(f"GET users: HTTP {status} {users}")
    user = next((u for u in users if u.get("username", "").lower() == email.lower()), None)
    temp = None
    if user is None:
        status, out = call("POST", "/api/v1/users", {"email": email, "resetPassword": False}, token)
        if status not in (200, 201):
            sys.exit(f"create user {email}: HTTP {status} {out}")
        user, temp = {"id": out["id"]}, out["tempPassword"]
        print(f"user {email} created")
    # the System administrator role, at the scope of the tenant the generated administrator holds it on
    status, out = call("GET", "/api/v1/authorization/access-rules", token=token)
    if status != 200:
        sys.exit(f"GET access rules: HTTP {status} {out}")
    rules = out.get("accessRules", [])
    sysadmin = next((r for r in rules if r.get("roleName") == "System administrator" and r.get("scopeType") == "tenant"), None)
    if sysadmin is None:
        sys.exit("no System administrator access rule on the tenant to copy")
    if not any(r.get("subjectId", "").lower() == email.lower() and r.get("roleId") == sysadmin["roleId"]
               and r.get("scopeType") == "tenant" for r in rules):
        body = {"subjectId": email, "subjectType": "user", "roleId": sysadmin["roleId"],
                "scopeId": sysadmin["scopeId"], "scopeType": "tenant"}
        status, out = call("POST", "/api/v1/authorization/access-rules", body, token)
        if status not in (200, 201):
            sys.exit(f"access rule for {email}: HTTP {status} {out}")
        print(f"{email}: System administrator on tenant {sysadmin.get('scopeName', sysadmin['scopeId'])}")
    if try_login(email, new):
        print(f"{email} logs in with the configured password")
        return
    if temp is None:   # existing user with another password: issue a temporary one, then set ours
        status, out = call("POST", f"/api/v1/users/{user['id']}/password", {}, token)
        if status != 200 or not isinstance(out, dict) or not out.get("tempPassword"):
            sys.exit(f"reset password of {email}: HTTP {status}")
        temp = out["tempPassword"]
    user_token = try_login(email, temp)
    if not user_token:
        sys.exit(f"{email} cannot log in with its temporary password")
    status, out = call("POST", "/api/v1/me/password", {"currentPassword": temp, "newPassword": new}, user_token)
    if status not in (200, 204):
        sys.exit(f"set password of {email}: HTTP {status} {out} (Run:ai's password policy: upper and lower case, a digit, a symbol)")
    for _ in range(12):   # the identity service may take a moment to accept the new password
        if try_login(email, new):
            print(f"{email} logs in with the configured password")
            return
        time.sleep(5)
    sys.exit(f"{email} does not log in with the configured password")


def template(token: str, path: str) -> None:
    """Create or update a workload template from a JSON file {"kind": "trainings"|"workspaces", "meta": ..., "spec": ...}."""
    with open(path, encoding="utf-8") as f:
        t = json.load(f)
    kind, name = t.pop("kind"), t["meta"]["name"]
    status, out = call("GET", "/api/v1/workload-templates", token=token)
    if status != 200:
        sys.exit(f"GET templates: HTTP {status} {out}")
    found = next((e for e in out.get("entries", []) if e["meta"]["name"] == name), None)
    if found:   # an update takes only name and description in meta; the scope stays as created
        upd = {"meta": {k: v for k, v in t["meta"].items() if k in ("name", "description")}, "spec": t["spec"]}
        status, out = call("PUT", f"/api/v1/workload-templates/{kind}/{found['meta']['id']}", upd, token)
        verb = "updated"
    else:
        status, out = call("POST", f"/api/v1/workload-templates/{kind}", t, token)
        verb = "created"
    if status not in (200, 201, 202):
        sys.exit(f"template {name}: HTTP {status} {out}")
    print(f"template {name} {verb}")


def templates(token: str) -> list:
    """The workload templates: [(name, kind, id)], kind as in the URL (trainings, workspaces)."""
    status, out = call("GET", "/api/v1/workload-templates", token=token)
    if status != 200:
        sys.exit(f"GET templates: HTTP {status} {out}")
    kinds = {"Training": "trainings", "Workspace": "workspaces"}
    return [(e["meta"]["name"], kinds.get(e["meta"].get("workloadType", ""), ""), e["meta"]["id"]) for e in out.get("entries", [])]


def template_delete(token: str, name: str) -> None:
    """Delete the workload template of that name, if there is one (T-128: half-GPU AMD templates when fractions are off)."""
    for n, kind, tid in templates(token):
        if n == name:
            status, out = call("DELETE", f"/api/v1/workload-templates/{kind}/{tid}", token=token)
            if status not in (200, 202, 204):
                sys.exit(f"delete template {name}: HTTP {status} {out}")
            print(f"template {name} deleted")
            return
    print(f"template {name} not present")


# read-only fields of a department as GET returns it; PUT takes the rest back unchanged
DEPT_READ_ONLY = {"id", "name", "clusterId", "createdAt", "createdBy", "updatedAt", "updatedBy", "effective", "parent",
                  "parentId", "status", "totalResources", "overtimeData", "children", "projectsAggregatedResources"}


def all_departments(token: str) -> list:
    """Each department as its own GET returns it: the list leaves out defaultNodePools and description."""
    status, out = call("GET", "/api/v1/org-unit/departments", token=token)
    if status != 200:
        sys.exit(f"GET departments: HTTP {status} {out}")
    full = []
    for d in out.get("departments", []):
        status, one = call("GET", f"/api/v1/org-unit/departments/{d['id']}", token=token)
        if status != 200:
            sys.exit(f"GET department {d.get('name')}: HTTP {status} {one}")
        full.append(one)
    return full


def pool_order(token: str, order: list) -> None:
    """Set the default node pool order on every department (T-125): a workload submitted without node pools tries them
    in this order, so it lands where its GPU type exists instead of in a pool without GPUs."""
    for d in all_departments(token):
        if d.get("defaultNodePools") != order:
            body = {k: v for k, v in d.items() if k not in DEPT_READ_ONLY}
            body["defaultNodePools"] = order
            status, res = call("PUT", f"/api/v1/org-unit/departments/{d['id']}", body, token)
            if status not in (200, 202):
                sys.exit(f"department {d.get('name')}: HTTP {status} {res}")
        print(f"department {d.get('name')} default node pools {','.join(order)}")


# T-146 R7 (run-ai#3945): the cluster-scope policy of each Run:ai workload type, where its default node pools sit
# (a distributed workload has them per role). oif's types only: no NIM services; the fallback policy is not documented.
POLICY_POOLS = {"workspaces": [()], "trainings": [()], "inferences": [()], "distributed-inferences": [()],
                "distributed": [("master",), ("worker",)]}
POLICY_NAME = "oif-default-node-pools"   # used only when the cluster has no policy of that type yet


def cluster_policy(token: str, kind: str, cluster: str) -> dict | None:
    """The cluster-scope policy of one workload type as GET returns it, None when there is none."""
    status, out = call("GET", f"/api/v2/policy/{kind}?scope=cluster&clusterId={cluster}&noCreationMode=true", token=token)
    if status == 404:
        return None
    if status != 200 or not isinstance(out, dict):
        sys.exit(f"GET {kind} policy: HTTP {status} {out}")
    return out


def policy_pools(policy: dict | None, kind: str) -> list:
    """The default node pools of each role in a policy, one entry per role (None where unset)."""
    defaults = ((policy or {}).get("policy") or {}).get("defaults") or {}
    found = []
    for path in POLICY_POOLS[kind]:
        d = defaults
        for key in path:
            d = d.get(key) or {}
        found.append(d.get("nodePools"))
    return found


def pool_policy(token: str, order: list) -> None:
    """Make ORDER the default node pools of every workload type's cluster-scope policy (T-146 R7). Covers workloads
    submitted from the Run:ai UI, CLI or API in any department, also ones created after install; the rest of an
    existing policy is kept. Pods created with kubectl do not read policies: they follow the departments' order
    (pool_order), which policies override for the types they cover."""
    cluster = clusters(token)[0]["uuid"]
    for kind, paths in POLICY_POOLS.items():
        current = cluster_policy(token, kind, cluster)
        if policy_pools(current, kind) != [order] * len(paths):
            body = {k: v for k, v in ((current or {}).get("policy") or {}).items()
                    if k in ("defaults", "rules", "imposedAssets") and v is not None}
            defaults = body.setdefault("defaults", {})
            for path in paths:
                d = defaults
                for key in path:   # a role GET returns as null becomes an object
                    if not isinstance(d.get(key), dict):
                        d[key] = {}
                    d = d[key]
                d["nodePools"] = order
            name = ((current or {}).get("meta") or {}).get("name") or POLICY_NAME
            status, out = call("PUT", f"/api/v2/policy/{kind}",
                               {"meta": {"scope": "cluster", "clusterId": cluster, "name": name}, "policy": body}, token)
            if status not in (200, 201, 202):
                sys.exit(f"{kind} policy: HTTP {status} {out}")
            if policy_pools(cluster_policy(token, kind, cluster), kind) != [order] * len(paths):
                sys.exit(f"{kind} policy: default node pools not {','.join(order)} after the update")
        print(f"{kind} policy default node pools {','.join(order)}")


def pool_policies(token: str) -> None:
    cluster = clusters(token)[0]["uuid"]
    for kind in POLICY_POOLS:
        pools_ = policy_pools(cluster_policy(token, kind, cluster), kind)
        print(kind, " ".join(",".join(p) if p else "-" for p in pools_))


def departments(token: str) -> None:
    for d in all_departments(token):
        print(f"{d.get('name')} {','.join(d.get('defaultNodePools') or ['-'])}")


def nodes(token: str) -> None:
    """Print each node as Run:ai sees it: name, GPU type, GPU count (the count last, for scripts)."""
    status, out = call("GET", "/api/v1/nodes", token=token)
    if status != 200:
        sys.exit(f"GET nodes: HTTP {status} {out}")
    for n in out.get("nodes", []):
        g = n.get("gpuInfo") or {}
        print(f"{n.get('name')} type={g.get('gpuType', '-').replace(' ', '')} gpus {g.get('gpuCount', 0)}")


def workloads(token: str) -> None:
    """Print each workload as the Workloads page shows it: name, type, phase, project (T-201: a Dynamo deployment)."""
    status, out = call("GET", "/api/v1/workloads", token=token)
    if status != 200:
        sys.exit(f"GET workloads: HTTP {status} {out}")
    for w in out.get("workloads", []):
        print(w.get("name"), w.get("type", "-").replace(" ", ""), w.get("phase", "-"), w.get("projectName", "-"))


def compute_presets(token: str, path: str, kinds: list) -> None:
    """T-140: oif's compute presets ("compute resources" in the Run:ai UI), one per GPU vendor and size, tenant-wide.
    oif's are the ones whose description starts with "oif:"; presets of other names are left alone."""
    with open(path, encoding="utf-8") as f:
        wanted = [p for p in json.load(f) if p["vendor"] in kinds]
    status, out = call("GET", "/api/v1/asset/compute", token=token)
    if status != 200:
        sys.exit(f"GET compute presets: HTTP {status} {out}")
    have = {e["meta"]["name"]: e for e in out.get("entries", [])}
    for p in wanted:
        meta, spec, name = p["meta"], p["spec"], p["meta"]["name"]
        if name in have:
            cur = have[name]
            if cur["meta"].get("description") == meta["description"] and all(cur.get("spec", {}).get(k) == v for k, v in spec.items()):
                print(f"compute preset {name} unchanged")
                continue
            status, out = call("PUT", f"/api/v1/asset/compute/{cur['meta']['id']}", {"meta": meta, "spec": spec}, token)
            verb = "updated"
        else:
            status, out = call("POST", "/api/v1/asset/compute", {"meta": dict(meta, scope="tenant"), "spec": spec}, token)
            verb = "created"
        if status not in (200, 201, 202):
            sys.exit(f"compute preset {name}: HTTP {status} {out}")
        print(f"compute preset {name} {verb}")
    keep = {p["meta"]["name"] for p in wanted}
    for name, e in have.items():
        if name not in keep and (e["meta"].get("description") or "").startswith("oif:"):
            status, out = call("DELETE", f"/api/v1/asset/compute/{e['meta']['id']}", token=token)
            if status not in (200, 202, 204):
                sys.exit(f"delete compute preset {name}: HTTP {status} {out}")
            print(f"compute preset {name} deleted")


def telemetry(token: str, kind: str) -> None:
    """Print what the Overview page shows for KIND: GET /api/v1/nodes/telemetry for the (only) cluster."""
    cid = clusters(token)[0]["uuid"]
    status, out = call("GET", f"/api/v1/nodes/telemetry?telemetryType={kind}&clusterId={cid}", token=token)
    if status != 200:
        sys.exit(f"GET /api/v1/nodes/telemetry {kind}: HTTP {status} {out}")
    values = [float(v["value"]) for v in out.get("values") or []]
    print(f"{sum(values):g}" if values else "none")


def all_topologies(token: str) -> list:
    status, out = call("GET", "/api/v1/network-topologies", token=token)
    if status != 200:
        sys.exit(f"GET network-topologies: HTTP {status} {out}")
    return (out or {}).get("networkTopologies") or []


def link_pools(token: str, topology_id: str | None, pools_: list) -> None:
    """Set (or with None clear) the node pools' network topology. A PATCH without networkTopologyId clears it too, so
    the field is always sent."""
    for p in all_pools(token):
        if p.get("name") in pools_ and p.get("networkTopologyId") != topology_id:
            status, out = call("PATCH", f"/api/v1/node-pools/{p['id']}", {"networkTopologyId": topology_id}, token)
            if status not in (200, 202):
                sys.exit(f"node pool {p.get('name')}: network topology not set: HTTP {status} {out}")


def network_topology_delete(token: str, name: str) -> None:
    for t in all_topologies(token):
        if t.get("name") == name:
            link_pools(token, None, [p.get("name") for p in all_pools(token) if p.get("networkTopologyId") == t["id"]])
            status, out = call("DELETE", f"/api/v1/network-topologies/{t['id']}", token=token)
            if status not in (200, 202, 204):
                sys.exit(f"delete network topology {name}: HTTP {status} {out}")
            print(f"network topology {name} deleted")


def network_topology(token: str, name: str, pools_: list, levels: list) -> None:
    """KAI keeps a workload's pods inside one value of a level; Run:ai adds kai.scheduler/topology and a preferred
    placement at the lowest level to every workload submitted into a node pool linked to the topology."""
    t = next((x for x in all_topologies(token) if x.get("name") == name), None)
    if t and t.get("levels") != levels:   # levels cannot be changed in place
        network_topology_delete(token, name)
        t = None
    if not t:
        cl = clusters(token)
        if not cl:
            sys.exit("no Run:ai cluster registered")
        status, out = call("POST", "/api/v1/network-topologies", {"name": name, "clusterId": cl[0]["uuid"], "levels": levels}, token)
        if status not in (200, 201, 202):
            sys.exit(f"create network topology {name}: HTTP {status} {out}")
    for _ in range(60):
        t = next((x for x in all_topologies(token) if x.get("name") == name), {})
        if t.get("phase") == "Ready":
            break
        time.sleep(5)
    else:
        sys.exit(f"network topology {name} is not Ready after 5 min (phase {t.get('phase')})")
    missing = set(pools_) - {p.get("name") for p in all_pools(token)}
    if missing:
        sys.exit(f"node pools not found: {', '.join(sorted(missing))}")
    link_pools(token, t["id"], pools_)
    print(f"network topology {name} Ready, levels {' > '.join(levels)}, node pools {', '.join(pools_)}")


def network_topologies(token: str) -> None:
    for t in all_topologies(token):
        print(f"{t.get('name')} source={t.get('source')} phase={t.get('phase')} levels={','.join(t.get('levels') or [])} "
              f"pools={','.join(t.get('nodePools') or []) or '-'}")


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    token = login()
    if cmd == "check":
        for c in clusters(token):
            print(c.get("name"), c.get("uuid"), c.get("version", ""), c.get("lastLiveness", ""))
    elif cmd == "nodes":
        nodes(token)
    elif cmd == "project" and len(sys.argv) == 5:
        project(token, sys.argv[2], {"default": (float(sys.argv[3]), float(sys.argv[4]))})
    elif cmd == "project-pools" and len(sys.argv) >= 4:
        quotas = {}
        for q in sys.argv[3:]:
            pool, _, gpus = q.partition("=")
            quotas[pool] = (float(gpus), -1)
        project(token, sys.argv[2], quotas)
    elif cmd == "node-pool" and len(sys.argv) == 5:
        create_node_pool(token, *sys.argv[2:])
    elif cmd == "pools":
        pools(token)
    elif cmd == "departments":
        departments(token)
    elif cmd == "pool-order" and len(sys.argv) >= 3:
        pool_order(token, sys.argv[2:])
    elif cmd == "pool-policy" and len(sys.argv) >= 3:
        pool_policy(token, sys.argv[2:])
    elif cmd == "pool-policies" and len(sys.argv) == 2:
        pool_policies(token)
    elif cmd == "admin" and len(sys.argv) == 3:
        admin(token, sys.argv[2])
    elif cmd == "template" and len(sys.argv) == 3:
        template(token, sys.argv[2])
    elif cmd == "templates" and len(sys.argv) == 2:
        for name, kind, _ in templates(token):
            print(name, kind)
    elif cmd == "template-delete" and len(sys.argv) == 3:
        template_delete(token, sys.argv[2])
    elif cmd == "workloads" and len(sys.argv) == 2:
        workloads(token)
    elif cmd == "compute-presets" and len(sys.argv) >= 3:
        compute_presets(token, sys.argv[2], sys.argv[3:])
    elif cmd == "telemetry" and len(sys.argv) == 3:
        telemetry(token, sys.argv[2])
    elif cmd == "network-topology" and len(sys.argv) >= 5:
        network_topology(token, sys.argv[2], [p for p in sys.argv[3].split(",") if p], sys.argv[4:])
    elif cmd == "network-topologies" and len(sys.argv) == 2:
        network_topologies(token)
    elif cmd == "network-topology-delete" and len(sys.argv) == 3:
        network_topology_delete(token, sys.argv[2])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
