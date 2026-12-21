#!/bin/bash
# T-146 R7 (run-ai#3945): runai_api.py pool-policy against a stubbed Run:ai API (a policy created per workload type
# when the cluster has none, nothing when up to date, an existing policy's other defaults and rules kept, a distributed
# policy's node pools set per role), and stage one-vendor setting both the departments' order and the policies.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
OIF_HOME=$ROOT
for f in "$ROOT"/installer/stages/*.sh; do
  # shellcheck source=/dev/null
  . "$f"
done

api() {   # scenario: what the stubbed server holds; prints the calls that change something, then pool-policies
  RUNAI_URL=https://x PYTHONPATH="$ROOT/installer/tools" python3 - "$@" <<'PY'
import json, sys, runai_api as r
ORDER = ["nvidia", "amd", "default"]
scenario = sys.argv[1]
held = {}
if scenario == "same":
    for k in ("workspaces", "trainings", "inferences", "distributed-inferences"):
        held[k] = {"meta": {"name": "x"}, "policy": {"defaults": {"nodePools": ORDER}}}
    held["distributed"] = {"meta": {"name": "x"}, "policy": {"defaults": {"master": {"nodePools": ORDER}, "worker": {"nodePools": ORDER}}}}
if scenario == "other":
    held["workspaces"] = {"meta": {"name": "team-rules", "id": "w1"},
                          "policy": {"defaults": {"nodePools": ["default"], "compute": {"cpuCoreRequest": 1}},
                                     "rules": {"compute": {"gpuDevicesRequest": {"max": 2}}}, "imposedAssets": None,
                                     "status": {"phase": "Ready"}}}
    held["distributed"] = {"meta": {"name": "d"}, "policy": {"defaults": {"master": None, "worker": {"nodePools": ["amd"]}}}}
calls = []
def call(method, path, body=None, token=None):
    if path == "/api/v1/clusters":
        return 200, [{"uuid": "c1"}]
    kind = path.split("/api/v2/policy/")[1].split("?")[0]
    if method == "GET":
        assert "scope=cluster&clusterId=c1" in path, path
        return (200, held[kind]) if kind in held else (404, {"code": 404, "message": "the tenant does not have any policies yet"})
    calls.append(f"{method} {kind} {json.dumps(body, sort_keys=True)}")
    held[kind] = {"meta": body["meta"], "policy": body["policy"]}
    return 200, held[kind]
r.call = call
r.pool_policy("t", ORDER)
print("|".join(calls))
r.pool_policies("t")
PY
}
out=$(api none)
eq "$(sed -n 6p <<< "$out")" \
  'PUT workspaces {"meta": {"clusterId": "c1", "name": "oif-default-node-pools", "scope": "cluster"}, "policy": {"defaults": {"nodePools": ["nvidia", "amd", "default"]}}}|PUT trainings {"meta": {"clusterId": "c1", "name": "oif-default-node-pools", "scope": "cluster"}, "policy": {"defaults": {"nodePools": ["nvidia", "amd", "default"]}}}|PUT inferences {"meta": {"clusterId": "c1", "name": "oif-default-node-pools", "scope": "cluster"}, "policy": {"defaults": {"nodePools": ["nvidia", "amd", "default"]}}}|PUT distributed-inferences {"meta": {"clusterId": "c1", "name": "oif-default-node-pools", "scope": "cluster"}, "policy": {"defaults": {"nodePools": ["nvidia", "amd", "default"]}}}|PUT distributed {"meta": {"clusterId": "c1", "name": "oif-default-node-pools", "scope": "cluster"}, "policy": {"defaults": {"master": {"nodePools": ["nvidia", "amd", "default"]}, "worker": {"nodePools": ["nvidia", "amd", "default"]}}}}' \
  "no policies: one per workload type, node pools per role for distributed:"
eq "$(sed -n '7,$p' <<< "$out" | tr '\n' ';')" \
  "workspaces nvidia,amd,default;trainings nvidia,amd,default;inferences nvidia,amd,default;distributed-inferences nvidia,amd,default;distributed nvidia,amd,default nvidia,amd,default;" \
  "pool-policies prints each type's order:"
eq "$(api same | sed -n 6p)" "" "up to date: no change:"
eq "$(api other | sed -n 6p | tr '|' '\n' | grep -E '^PUT (workspaces|distributed) ' | tr '\n' '|')" \
  'PUT workspaces {"meta": {"clusterId": "c1", "name": "team-rules", "scope": "cluster"}, "policy": {"defaults": {"compute": {"cpuCoreRequest": 1}, "nodePools": ["nvidia", "amd", "default"]}, "rules": {"compute": {"gpuDevicesRequest": {"max": 2}}}}}|PUT distributed {"meta": {"clusterId": "c1", "name": "d", "scope": "cluster"}, "policy": {"defaults": {"master": {"nodePools": ["nvidia", "amd", "default"]}, "worker": {"nodePools": ["nvidia", "amd", "default"]}}}}|' \
  "existing policies: name, other defaults and rules kept, only the node pools changed:"

CALLS=$SANDBOX/calls
runai_api() { echo "runai_api $*" >> "$CALLS"; echo ok; }
kc() { :; }
multi_node() { true; }
gpu_count() { echo 1; }
rm -f "$CALLS"; ( stage_one_vendor ) > "$SANDBOX/out" 2>&1 || fail "stage failed: $(cat "$SANDBOX/out")"
eq "$(tr '\n' '|' < "$CALLS")" "runai_api pool-order nvidia amd default|runai_api pool-policy nvidia amd default|" \
  "stage one-vendor: departments' order, then the policies:"
finish
