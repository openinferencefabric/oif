# shellcheck shell=bash
# T-105 Run:ai on NVIDIA: what Run:ai expects to find (Prometheus, an ingress controller, a domain with TLS),
# then open-source Run:ai (control plane and cluster on this cluster) with its own installer.

RUNAI_CLUSTER_NAME=oif
PKI=$STATE/pki

prometheus_rev() {   # the chart version and oif's values: a change in either upgrades the release (T-135)
  echo "$KPS_VERSION $(cat "$OIF_HOME"/platform/observability/kps-values*.yaml | sha256sum | cut -c1-12)"; }
register_stage prometheus prometheus_rev
stage_prometheus() {
  local chart=$STATE/charts/kube-prometheus-stack-$KPS_VERSION.tgz pw; mkdir -p "$STATE/charts"
  [ -s "$chart" ] || fetch_pinned "https://github.com/prometheus-community/helm-charts/releases/download/kube-prometheus-stack-$KPS_VERSION/kube-prometheus-stack-$KPS_VERSION.tgz" "$KPS_SHA256" "$chart"
  kc create namespace monitoring --dry-run=client -o yaml | kc apply -f - >> "$LOG"
  pw=$(mktemp); chmod 600 "$pw"; printf '%s' "$GRAFANA_ADMIN_PASSWORD" > "$pw"   # a file, not a command-line argument
  kc -n monitoring create secret generic grafana-admin --from-literal=admin-user=admin --from-file=admin-password="$pw" \
    --dry-run=client -o yaml | kc apply -f - >> "$LOG"; rm -f "$pw"
  log "kube-prometheus-stack $KPS_VERSION (3-5 min)"
  local more=(); multi_node && { platform_render observability/kps-values-multinode.yaml; more=(-f "$STATE/kps-values-multinode.yaml"); }
  platform_ha && { export PG_HOST GRAFANA_DB_SECRET; platform_render observability/kps-values-ha.yaml; more+=(-f "$STATE/kps-values-ha.yaml"); }
  hl upgrade --install kps "$chart" -n monitoring -f "$OIF_HOME/platform/observability/kps-values.yaml" "${more[@]}" --wait --timeout 15m >> "$LOG" 2>&1 \
    || die "kube-prometheus-stack failed (kubectl -n monitoring get pods)"
  ok "Prometheus, Grafana and Alertmanager running (namespace monitoring)"
}

register_stage ingress HAPROXY_INGRESS_VERSION
stage_ingress() {
  local chart=$STATE/charts/kubernetes-ingress-$HAPROXY_INGRESS_VERSION.tgz ip; mkdir -p "$STATE/charts"
  [ -s "$chart" ] || fetch_pinned "https://github.com/haproxytech/helm-charts/releases/download/kubernetes-ingress-$HAPROXY_INGRESS_VERSION/kubernetes-ingress-$HAPROXY_INGRESS_VERSION.tgz" "$HAPROXY_INGRESS_SHA256" "$chart"
  export INGRESS_IP; INGRESS_IP=$(first_ip "$METALLB_RANGE")
  render "$OIF_HOME/platform/ingress/haproxy-values.yaml" > "$STATE/haproxy-values.yaml"
  local more=(); multi_node && { platform_render ingress/haproxy-values-multinode.yaml; more=(-f "$STATE/haproxy-values-multinode.yaml"); }
  hl upgrade --install haproxy-ingress "$chart" -n haproxy-controller --create-namespace -f "$STATE/haproxy-values.yaml" "${more[@]}" --wait --timeout 10m >> "$LOG" 2>&1 \
    || die "HAProxy ingress controller failed (kubectl -n haproxy-controller get pods)"
  ip=$(kc -n haproxy-controller get svc haproxy-ingress-kubernetes-ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
  [ "$ip" = "$INGRESS_IP" ] || die "ingress got address '$ip', expected $INGRESS_IP (is it free in the MetalLB pool?)"
  ok "HAProxy ingress (class haproxy) on $ip"
}

register_stage pki
stage_pki() {   # a private CA (10 years) and one certificate for the Run:ai domain, its workloads and inference endpoints
  local d; d=$(runai_domain); RUNAI_DOMAIN=$d; save RUNAI_DOMAIN "$d"
  mkdir -p "$PKI"; chmod 700 "$PKI"
  if [ ! -s "$PKI/ca.crt" ]; then
    openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes -keyout "$PKI/ca.key" -out "$PKI/ca.crt" \
      -subj "/O=Open Inference Fabric/CN=oif local CA $(hostname -s | cut -c1-20)" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>>"$LOG" || die "cannot create the CA"
  fi
  openssl req -newkey rsa:2048 -nodes -keyout "$PKI/tls.key" -out "$PKI/tls.csr" -subj "/CN=$d" 2>>"$LOG"
  printf 'subjectAltName=DNS:%s,DNS:*.%s,DNS:*.inference.%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\n' \
    "$d" "$d" "$d" > "$PKI/tls.ext"
  openssl x509 -req -in "$PKI/tls.csr" -CA "$PKI/ca.crt" -CAkey "$PKI/ca.key" -CAcreateserial -days 825 -sha256 \
    -extfile "$PKI/tls.ext" -out "$PKI/tls.crt" 2>>"$LOG" || die "cannot sign the certificate"
  chmod 600 "$PKI"/*.key
  openssl verify -CAfile "$PKI/ca.crt" "$PKI/tls.crt" >/dev/null || die "certificate does not verify against the CA"
  backup_file "$UHOME/oif-ca.crt"; install -m 644 -o "$INSTALL_USER" "$PKI/ca.crt" "$UHOME/oif-ca.crt"
  ok "certificate for $d and *.$d (CA for browsers: $UHOME/oif-ca.crt)"
}

RUNAI_DNS_REV=2   # 2: forward only to the host's DNS servers that answer
register_stage runai-dns RUNAI_DNS_REV
stage_runai_dns() {   # cluster DNS answers the Run:ai domain itself, and forwards only to DNS servers that answer
  export RUNAI_DOMAIN INGRESS_IP; RUNAI_DOMAIN=$(runai_domain); INGRESS_IP=$(first_ip "$METALLB_RANGE")
  local patch dnsip r s answering=""
  # A host DNS server that refuses queries makes pods fail lookups at random (CoreDNS spreads queries over every
  # server in /etc/resolv.conf). Forward only to the servers that answer; keep /etc/resolv.conf if none does.
  for s in $(host_nameservers); do [[ $(dns_query "$s" registry.k8s.io) == "rcode 0 "?* ]] && answering+=" $s"; done
  if [ -n "$answering" ]; then ok "cluster DNS forwards to:$answering"
  else warn "no host DNS server answered a test query: CoreDNS keeps /etc/resolv.conf"; fi
  patch=$(BLOCK=$(render "$OIF_HOME/platform/runai/coredns-block.txt") CUR=$(kc -n kube-system get cm coredns -o jsonpath='{.data.Corefile}') FWD=$answering python3 -c '
import json, os, re
cur = re.sub(r"# BEGIN oif runai-dns.*?# END oif runai-dns\n?", "", os.environ["CUR"], flags=re.S)
fwd = os.environ["FWD"].split()
if fwd:   # the main server block forwards to the answering servers instead of /etc/resolv.conf (or an older list)
    cur = re.sub(r"forward \. [^{\n]*\{", "forward . " + " ".join(fwd) + " {", cur, count=1)
print(json.dumps({"data": {"Corefile": os.environ["BLOCK"].rstrip("\n") + "\n" + cur}}))') || die "cannot build the CoreDNS configuration"
  kc -n kube-system patch configmap coredns --type merge -p "$patch" >> "$LOG" || die "CoreDNS configuration rejected"
  kc -n kube-system rollout restart deploy/coredns >> "$LOG"
  kc -n kube-system rollout status deploy/coredns --timeout=180s >> "$LOG" || die "CoreDNS did not restart (kubectl -n kube-system logs deploy/coredns)"
  dnsip=$(kc -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
  # old CoreDNS pods keep answering for a few seconds after the rollout reports done: wait for the new answer
  local n=0; until [ "$(dns_query "$dnsip" "check.$RUNAI_DOMAIN")" = "rcode 0 $INGRESS_IP" ] \
    && [ "$(dns_query "$dnsip" "$RUNAI_DOMAIN")" = "rcode 0 $INGRESS_IP" ]; do
    n=$((n + 1)); [ $n -ge 30 ] && die "cluster DNS answers '$(dns_query "$dnsip" "check.$RUNAI_DOMAIN")' for check.$RUNAI_DOMAIN (expected $INGRESS_IP)"
    sleep 2; done
  ok "cluster DNS: $RUNAI_DOMAIN and *.$RUNAI_DOMAIN -> $INGRESS_IP"
}

register_stage runai RUNAI_VERSION
stage_runai() {
  local bin=$STATE/bin/runai-installer-$RUNAI_VERSION w=$STATE/runai rc=0; mkdir -p "$STATE/bin" "$w"; chmod 700 "$w"
  [ -x "$bin" ] || { fetch_pinned "https://github.com/dsx-ai-factory/run-ai/releases/download/$RUNAI_VERSION/runai-installer-linux-amd64" "$RUNAI_INSTALLER_SHA256" "$bin"; chmod 755 "$bin"; }
  RUNAI_DOMAIN=$(runai_domain); runai_placement
  export RUNAI_VERSION RUNAI_CLUSTER_NAME RUNAI_DOMAIN RUNAI_TLS_CERT=$PKI/tls.crt RUNAI_TLS_KEY=$PKI/tls.key RUNAI_CA_CERT=$PKI/ca.crt
  render "$OIF_HOME/platform/runai/config.yaml" > "$w/config.yaml"; chmod 600 "$w/config.yaml"
  getent hosts "$RUNAI_DOMAIN" >/dev/null || die "$RUNAI_DOMAIN does not resolve from this host (DNS for sslip.io blocked?)"
  # the installer's own output and logs stay in the root-only state folder; the readable log gets a filtered summary
  log "Run:ai $RUNAI_VERSION preflight checks"
  "$bin" install --config "$w/config.yaml" --kubeconfig "$KCFG" --preflight-only --output text --logs-dir "$w/logs" > "$w/preflight.txt" 2>&1 || rc=$?
  grep -viE 'password|secret|token|key' "$w/preflight.txt" | tail -40 | redact | sed 's/^/    /'
  [ $rc = 0 ] || die "Run:ai preflight failed (sudo less $w/preflight.txt)"
  # a failed earlier attempt leaves its hook jobs behind; a job with the same name would block the next one
  kc get namespace runai >/dev/null 2>&1 && kc -n runai delete jobs --field-selector status.successful=0 --ignore-not-found >> "$LOG" 2>&1
  log "Run:ai $RUNAI_VERSION install: control plane and cluster (15-30 min; sudo tail -f $w/logs/runai-installer.log)"
  "$bin" install --config "$w/config.yaml" --kubeconfig "$KCFG" -y --output text --step-timeout 15m --logs-dir "$w/logs" > "$w/install.txt" 2>&1 || rc=$?
  grep -viE 'password|secret|token|key' "$w/install.txt" | tail -40 | redact | sed 's/^/    /'
  [ $rc = 0 ] || die "Run:ai install failed (sudo less $w/install.txt; sudo less $w/logs/runai-installer.log)"
  ok "Run:ai $RUNAI_VERSION installed"
}

runai_placement() {   # installer settings that keep Run:ai on the platform nodes (multi-node), each as one line of JSON
  export RUNAI_SYSTEM_NODES RUNAI_CP_VALUES
  export RUNAI_CLUSTER_VALUES
  if ! multi_node; then RUNAI_SYSTEM_NODES='{"enabled": false}'; RUNAI_CP_VALUES='{}'; RUNAI_CLUSTER_VALUES='{}'; return 0; fi
  # the cluster chart's subcharts karta and gpu-fractioning (its controller, not the per-GPU daemons) take no global
  # affinity either (seen on the lab: both on a GPU node)
  RUNAI_CLUSTER_VALUES=$(LABEL=$SYSTEM_LABEL python3 -c '
import json, os
req = "affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0]"
v = {}
for p in ("karta", "kai-resource-management.kai-scheduler.gpu-fractioning"):
    v[f"{p}.{req}.key"] = os.environ["LABEL"]
    v[f"{p}.{req}.operator"] = "Exists"
print(json.dumps(v))')
  # the selector only names the nodes for the installer's preflight check (oif labels them, stage system-nodes)
  RUNAI_SYSTEM_NODES="{\"enabled\": true, \"mode\": \"required\", \"label\": \"$SYSTEM_LABEL\", \"manageLabels\": false, \"selector\": {\"$SYSTEM_LABEL\": \"true\"}}"
  # Helm --set values. The chart copies these subcharts' affinity from a YAML anchor, so the installer's global
  # affinity does not reach them; their volumes go on the platform's StorageClass.
  # With three control-plane nodes (ADR-022) every service runs at least two copies on different nodes, and the
  # database is the CloudNativePG cluster (stage platform-db): losing a node then loses no service.
  RUNAI_CP_VALUES=$(LABEL=$SYSTEM_LABEL SC=$(platform_sc) HA=$(platform_ha && echo 1) PG_HOST=$PG_HOST \
    PG_USER=$RUNAI_DB_USER PG_SECRET=$RUNAI_DB_SECRET python3 -c '
import json, os
label, sc, ha = os.environ["LABEL"], os.environ["SC"], os.environ["HA"] == "1"
req = "affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0]"
anti = "affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution[0]"
v = {}
for p in (("thanos.query", "thanos.receive", "nats") if ha else ("postgresql.primary", "thanos.query", "thanos.receive", "nats")):
    v[f"{p}.{req}.key"] = label
    v[f"{p}.{req}.operator"] = "Exists"
for p in ("postgresql.primary", "thanos.receive", "nats"):
    v[f"{p}.persistence.storageClass"] = sc
keycloak = ("nodeAffinity:\n  requiredDuringSchedulingIgnoredDuringExecution:\n    nodeSelectorTerms:\n"
            f"      - matchExpressions:\n          - key: {label}\n            operator: Exists\n")
if ha:
    del v["postgresql.primary.persistence.storageClass"]
    v.update({"postgresql.enabled": False, "global.postgresql.auth.host": os.environ["PG_HOST"],
              "global.postgresql.auth.username": os.environ["PG_USER"],
              "global.postgresql.auth.existingSecret": os.environ["PG_SECRET"],
              "global.replicaCount": 2, "global.requireDefaultPodAntiAffinity": True,
              # these two set their own count of 1, which the global count does not override
              "workloadsManager.replicaCount": 2, "workloadsHelper.replicaCount": 2,
              "keycloakx.autoscaling.enabled": True,   # at least 3 copies
              "thanos.query.autoscaling.enabled": True, "thanos.query.autoscaling.minReplicas": 2,
              "thanos.query.autoscaling.maxReplicas": 2,
              # every sample on all three receivers: any two of them keep metrics flowing; each keeps its own copy.
              # The chart lists the receivers in their hashring only with the headless service; without it the
              # ring is 127.0.0.1 alone and every write fails "insufficient nodes" (T-138)
              "thanos.receive.replicaCount": 3, "thanos.receive.replicationFactor": 3,
              "thanos.receive.service.additionalHeadless": True,
              "thanos.receive.persistence.storageClass": "local-path"})
    # the subcharts take an explicit affinity, so their copies are spread explicitly: one per node
    for p, sel in (("thanos.query", ("thanos", "query")), ("thanos.receive", ("thanos", "receive")), ("nats", ("nats", None))):
        v[f"{p}.{anti}.topologyKey"] = "kubernetes.io/hostname"
        for i, (key, val) in enumerate((k, x) for k, x in (("app.kubernetes.io/name", sel[0]), ("app.kubernetes.io/component", sel[1])) if x):
            v[f"{p}.{anti}.labelSelector.matchExpressions[{i}].key"] = key
            v[f"{p}.{anti}.labelSelector.matchExpressions[{i}].operator"] = "In"
            v[f"{p}.{anti}.labelSelector.matchExpressions[{i}].values[0]"] = val
    keycloak += ("podAntiAffinity:\n  requiredDuringSchedulingIgnoredDuringExecution:\n    - topologyKey: kubernetes.io/hostname\n"
                 "      labelSelector:\n        matchLabels:\n          app.kubernetes.io/name: keycloakx\n")
v["keycloakx.affinity"] = keycloak
print(json.dumps(v))')
}

RUNAI_FRACTIONS_MIN_DRIVER=615   # Run:ai 3.0 support matrix: GPU fractions need driver r615 or later
# Run:ai's cluster services take their copy count from the operator's RunaiConfig and KAI's Config, not from Helm values.
# The ones that stay single are operators (and two controllers) without a replica setting or leader election; while
# one restarts elsewhere, the UI, the API, scheduling and running workloads keep working. cluster-redis stays single
# too: copies of it do not replicate, and workspace login sessions (oauth2-proxy) stored in one were missing from the
# other, so Jupyter and other workspace URLs looped on the login (T-127). A restart only means logging in again.
RUNAI_SINGLE="anyworkload-controller application-controller cluster-redis kai-operator karta-operator krm-operator runai-cluster-gpu-fractioning runai-operator"
runai_ha_rev() { echo "$RUNAI_VERSION single-redis thanos-ring-2"; }
register_stage runai-ha runai_ha_rev
stage_runai_ha() {
  platform_ha || { ok "Run:ai cluster services: one copy each ($(multi_node && echo 'fewer than 3 control-plane nodes' || echo 'single node'))"; return 0; }
  thanos_receive_ring
  kc -n runai patch runaiconfig runai --type merge -p '{"spec":{"global":{"replicaCount":2,"requireDefaultPodAntiAffinity":true},"cluster-redis":{"replicas":1}}}' >> "$LOG" \
    || die "RunaiConfig rejected the replica settings"
  # with two copies KAI turns on leader election itself (--leader-elect=true): one scheduler decides at a time
  kc patch configs.kai.scheduler kai-config --type merge -p '{"spec":{"global":{"replicaCount":2,"requireDefaultPodAntiAffinityTerm":true}}}' >> "$LOG" \
    || die "KAI config rejected the replica settings"
  wait_for "Run:ai cluster services in two copies on different nodes" 900 10 runai_cluster_replicated \
    || die "Run:ai cluster services not replicated (kubectl -n runai get deploy,sts)"
}
runai_cluster_replicated() {   # every workload ready; all but the known single ones with 2+ copies, on 2+ nodes
  kc -n runai get deploy,sts -o json | SINGLE=$RUNAI_SINGLE python3 -c 'import json, os, sys
single = os.environ["SINGLE"].split()
items = json.load(sys.stdin)["items"]
ok = all(o["status"].get("readyReplicas", 0) == o["spec"]["replicas"] for o in items)
ok = ok and all(o["spec"]["replicas"] >= 2 for o in items if o["metadata"]["name"] not in single)
sys.exit(0 if ok and len(items) > len(single) else 1)' && [ "$(kc -n runai get pods -l app=runai-scheduler-default -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)" -ge 2 ]; }

THANOS_NS=runai-backend THANOS_RECEIVE=runai-backend-thanos-receive THANOS_QUERY=runai-backend-thanos-query
# Clusters installed before T-138 run the three receivers with a hashring of 127.0.0.1 alone, so the control plane has
# no cluster metrics (Overview: allocated, idle and free GPUs empty). The installer runs only on a new Run:ai version,
# so this puts in place what the chart renders with additionalHeadless: the headless service, the ring of every
# receiver, and the StatefulSet on that service (its serviceName cannot change: re-created, the pods and their volumes
# stay and are then replaced one at a time).
thanos_receive_ring() {
  local ns=$THANOS_NS r=$THANOS_RECEIVE w rc=0; w=$(mktemp -d)
  kc -n "$ns" get sts "$r" -o json > "$w/sts.json" || { rm -rf "$w"; die "Thanos receive $ns/$r not found"; }
  kc -n "$ns" get svc "$r" -o json > "$w/svc.json" || { rm -rf "$w"; die "service $ns/$r not found"; }
  kc -n "$ns" get configmap "$r" -o json > "$w/cm.json" || { rm -rf "$w"; die "configmap $ns/$r (the hashring) not found"; }
  W=$w python3 -c '
import json, os
w = os.environ["W"]; ld = lambda n: json.load(open(f"{w}/{n}.json"))
sts, svc, cm = ld("sts"), ld("svc"), ld("cm")
r, ns = sts["metadata"]["name"], sts["metadata"]["namespace"]; hl = r + "-headless"
spec = sts["spec"]; ctr = next(c for c in spec["template"]["spec"]["containers"] if c["name"] == "receive")
port = {p["name"]: p["containerPort"] for p in ctr["ports"]}
grpc, capnp = port["grpc"], port["capnproto"]
fqdn = lambda i: "%s-%d.%s.%s.svc.cluster.local" % (r, i, hl, ns)
ring = [{"endpoints": [{"address": "%s:%d" % (fqdn(i), grpc), "capnproto_address": "%s:%d" % (fqdn(i), capnp)}
                       for i in range(spec["replicas"])]}]
json.dump({"apiVersion": "v1", "kind": "Service",
           "metadata": {"name": hl, "namespace": ns, "labels": svc["metadata"].get("labels", {})},
           "spec": {"type": "ClusterIP", "clusterIP": "None", "selector": svc["spec"]["selector"],
                    "ports": [{"name": n, "port": port[n], "targetPort": n, "protocol": "TCP"} for n in ("http", "grpc", "capnproto")]}},
          open(f"{w}/headless.json", "w"))
key = next(k for k in cm["data"] if k.endswith(".json"))
if json.loads(cm["data"][key]) != ring:
    json.dump({"data": {key: json.dumps(ring, indent=2)}}, open(f"{w}/cm-patch.json", "w"))
local = "--receive.local-endpoint=$(NAME).%s.$(NAMESPACE).svc.cluster.local:%d" % (hl, grpc)
args = [local if a.startswith("--receive.local-endpoint=") else a for a in ctr["args"]]
if spec.get("serviceName") != hl or args != ctr["args"]:
    spec["serviceName"] = hl; ctr["args"] = args
    m = sts["metadata"]; sts["metadata"] = {k: m[k] for k in ("name", "namespace", "labels", "annotations") if k in m}
    sts.pop("status", None); json.dump(sts, open(f"{w}/sts-new.json", "w"))' || { rm -rf "$w"; die "cannot read the Thanos receive objects"; }
  kc apply -f "$w/headless.json" >> "$LOG" || rc=1
  [ ! -s "$w/cm-patch.json" ] || kc -n "$ns" patch configmap "$r" --type merge --patch-file "$w/cm-patch.json" >> "$LOG" || rc=1
  if [ $rc = 0 ] && [ -s "$w/sts-new.json" ]; then
    kc -n "$ns" delete sts "$r" --cascade=orphan --wait=true >> "$LOG" || rc=1
    if [ $rc = 0 ] && ! kc create -f "$w/sts-new.json" >> "$LOG" 2>&1; then
      W=$w python3 -c 'import json, os
s = json.load(open(os.environ["W"] + "/sts.json")); m = s["metadata"]
s["metadata"] = {k: m[k] for k in ("name", "namespace", "labels", "annotations") if k in m}; s.pop("status", None)
print(json.dumps(s))' | kc create -f - >> "$LOG" 2>&1 || warn "the original Thanos receive StatefulSet could not be restored either"
      rc=1
    fi
  fi
  rm -rf "$w"
  [ $rc = 0 ] || die "Thanos receive hashring not fixed (see $LOG; kubectl -n $ns get sts,svc,cm | grep thanos-receive)"
  # not kubectl rollout status: right after the re-creation the StatefulSet has no status and it returns at once
  wait_for "Thanos receivers restarted on the new settings, one at a time" 900 10 thanos_receive_rolled \
    || die "Thanos receivers not updated (kubectl -n $ns get pods | grep thanos-receive)"
  ok "Thanos receive: every receiver in the hashring ($(kc -n "$ns" get sts "$r" -o jsonpath='{.spec.replicas}') copies, each sample on all)"
}
thanos_receive_rolled() {   # every receiver on the StatefulSet's current revision and ready
  local s gen seen want updated ready cur upd
  s=$(kc -n "$THANOS_NS" get sts "$THANOS_RECEIVE" -o jsonpath='{.metadata.generation},{.status.observedGeneration},{.spec.replicas},{.status.updatedReplicas},{.status.readyReplicas},{.status.currentRevision},{.status.updateRevision}') || return 1
  IFS=, read -r gen seen want updated ready cur upd <<< "$s"
  [ -n "$upd" ] && [ "$gen" = "$seen" ] && [ "$updated" = "$want" ] && [ "$ready" = "$want" ] && [ "$cur" = "$upd" ]
}
runai_metrics_stored() {   # the cluster's Run:ai metrics are in the control plane (what Overview and Analytics read)
  local ip; ip=$(kc -n "$THANOS_NS" get svc "$THANOS_QUERY" -o jsonpath='{.spec.clusterIP}') || return 1
  curl -fsS -m 20 "http://$ip:9090/api/v1/query" --data-urlencode 'query=count(runai_node_nodepool)' \
    | python3 -c 'import json, sys; r = json.load(sys.stdin)["data"]["result"]; sys.exit(0 if r and float(r[0]["value"][1]) > 0 else 1)'
}

runai_fractions_rev() { echo "$RUNAI_VERSION $NVIDIA_DRIVER_BRANCH"; }   # a new driver branch can turn fractions on (ADR-032)
register_stage runai-fractions runai_fractions_rev
stage_runai_fractions() {   # the fractioning daemons (fractiond, mpsd) only where the driver supports them
  local v; v=$(nvidia_driver_oldest)   # on the NVIDIA nodes, wherever they are (multi-node: not this host)
  if [ -n "$v" ] && [ "${v%%.*}" -lt $RUNAI_FRACTIONS_MIN_DRIVER ]; then
    # the chart's CR targets every node with nvidia.com/gpu.present; adding a label no node carries keeps the
    # daemons off (mpsd crash-loops on older drivers). A Run:ai upgrade re-creates the CR, so this stage re-runs.
    fractioning_selector enabled
    wait_for "GPU fractioning daemons removed" 300 5 bash -c \
      "[ -z \"\$(kubectl --kubeconfig $KCFG -n runai get pods --no-headers -l app.kubernetes.io/managed-by=gpu-fractioning 2>/dev/null)\" ]" \
      || die "GPU fractioning daemons still running (kubectl -n runai get pods | grep fractioning)"
    warn "GPU fractions off: driver $v is older than r$RUNAI_FRACTIONS_MIN_DRIVER (whole GPUs, quotas and projects work)"
  else
    fractioning_selector ""
    ok "GPU fractions available (driver $v)"
  fi
}

fractioning_selector() {   # value: re-create the GpuFractioningConfig with oif.ai/gpu-fractions=<value> required ("" = not)
  local cur new; cur=$(kc get gpufractioningconfig default -o json) || die "GpuFractioningConfig default not found"
  new=$(WANT=$1 python3 -c '
import json, os, sys
o = json.load(sys.stdin); want = os.environ["WANT"]
sel = o["spec"].setdefault("nodeSelector", {})
if (sel.get("oif.ai/gpu-fractions") or "") == want: sys.exit(3)          # already as wanted
if want: sel["oif.ai/gpu-fractions"] = want
else: sel.pop("oif.ai/gpu-fractions", None)
m = o["metadata"]; o["metadata"] = {k: m[k] for k in ("name", "labels", "annotations") if k in m}
o.pop("status", None); print(json.dumps(o))' <<< "$cur") || { [ $? = 3 ] && return 0; die "cannot build GpuFractioningConfig"; }
  # nodeSelector is immutable and the object must be named "default" (no dry run possible): replace it, and put the
  # original back if the new one is rejected
  local old; old=$(python3 -c 'import json, sys
o = json.load(sys.stdin); m = o["metadata"]; o["metadata"] = {k: m[k] for k in ("name", "labels", "annotations") if k in m}
o.pop("status", None); print(json.dumps(o))' <<< "$cur")
  kc delete gpufractioningconfig default --wait=true >> "$LOG" || die "cannot delete GpuFractioningConfig"
  if ! kc create -f - <<< "$new" >> "$LOG" 2>&1; then
    kc create -f - <<< "$old" >> "$LOG" 2>&1 || warn "the original GpuFractioningConfig could not be restored either"
    die "new GpuFractioningConfig rejected (see $LOG); the original was restored"
  fi
}

runai_verify_rev() { echo "$RUNAI_VERSION metrics"; }
register_stage runai-verify runai_verify_rev
stage_runai_verify() {
  local ns code; RUNAI_DOMAIN=$(runai_domain)
  for ns in runai-backend runai; do
    wait_for "Run:ai pods running in $ns" 1800 15 pods_settled "$ns" \
      || { kc -n "$ns" get pods | grep -vE 'Running|Completed' | tee -a "$TLOG"; die "Run:ai pods in $ns are not all running"; }
  done
  code=$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$PKI/ca.crt" -m 20 "https://$RUNAI_DOMAIN/" || true)
  [[ $code =~ ^(200|30[0-9])$ ]] || die "https://$RUNAI_DOMAIN/ answered '$code' (kubectl -n runai-backend get ingress)"
  ok "Run:ai UI answers on https://$RUNAI_DOMAIN (HTTP $code, certificate trusted by the oif CA)"
  # the cluster's Prometheus sends Run:ai's metrics to the control plane; a refused write leaves the Overview empty
  wait_for "Run:ai metrics stored in the control plane" 600 15 runai_metrics_stored \
    || die "no cluster metrics in the control plane (kubectl -n runai logs prometheus-runai-0 -c prometheus | grep 'Failed to send')"
  echo "  Log in as the generated administrator (shown only to root):" | tee -a "$TLOG"
  echo "    sudo kubectl --kubeconfig $KCFG -n runai-backend get configmap runai-backend-tenants-manager -o jsonpath='{.data.ADMIN_USERNAME}'; echo" | tee -a "$TLOG"
  echo "    sudo kubectl --kubeconfig $KCFG -n runai-backend get secret runai-backend-gen-tenants-manager -o jsonpath='{.data.ADMIN_PASSWORD}' | base64 -d; echo" | tee -a "$TLOG"
}

runai_api() {   # args...: the oif Run:ai client, logged in as the generated administrator (secrets stay in env)
  RUNAI_URL="https://$(runai_domain)" RUNAI_CA="$PKI/ca.crt" \
  RUNAI_USER=$(kc -n runai-backend get configmap runai-backend-tenants-manager -o jsonpath='{.data.ADMIN_USERNAME}') \
  RUNAI_PASSWORD=$(kc -n runai-backend get secret runai-backend-gen-tenants-manager -o jsonpath='{.data.ADMIN_PASSWORD}' | base64 -d) \
    python3 "$OIF_HOME/installer/tools/runai_api.py" "$@"
}
pod_phase() { kc -n "$1" get pod gpu-quota-test -o jsonpath='{.status.phase}' 2>/dev/null; }

register_stage runai-admin RUNAI_ADMIN_EMAIL   # a new e-mail in the settings runs it again
stage_runai_admin() {   # the owner's administrator account from the settings; the generated test@run.ai stays for oif
  [ -n "${RUNAI_ADMIN_EMAIL:-}" ] || { warn "RUNAI_ADMIN_EMAIL not set: only the generated administrator exists"; return 0; }
  local why out
  why=$(check_runai_password "${RUNAI_ADMIN_PASSWORD:-}") \
    || die "RUNAI_ADMIN_PASSWORD: $why; set a new one with 'sudo ./oif install --reconfigure'"
  out=$(RUNAI_NEW_PASSWORD=$RUNAI_ADMIN_PASSWORD runai_api admin "$RUNAI_ADMIN_EMAIL" 2>&1) || die "Run:ai administrator $RUNAI_ADMIN_EMAIL: $out"
  sed 's/^/    /' <<< "$out" | tee -a "$TLOG"
  ok "log in to Run:ai as $RUNAI_ADMIN_EMAIL with the password from the settings"
}

# T-115: oif's patches to Run:ai (patches/runai/): cluster-sync counts AMD GPUs on nodes that also have NVIDIA GPUs,
# the web UI shows the AMD logo for ROCm images, the operator reports fractions unavailable when no node runs them.
# Each patched component is built from the tagged source in a Job,
# layered onto its stock image, loaded into containerd and switched on. RUNAI_PATCHES=none puts the stock images back.
# The stage reruns when a patch, a build script, a pinned version or RUNAI_PATCHES changes.
runai_patch_rev() { cat "$OIF_HOME"/patches/runai/build-*.sh "$OIF_HOME"/patches/runai/"$RUNAI_VERSION"/*.patch 2>/dev/null \
  | { cat; echo "$GO_BUILD_IMAGE $NODE_BUILD_IMAGE $CRANE_VERSION $CRANE_SHA256 $RUNAI_SOURCE_SHA256 ${RUNAI_PATCHES:-}"; } | sha256sum | cut -c1-12; }
RUNAI_STOCK_REGISTRY=nvcr.io/nvidia/runai-oss
RUNAI_PATCH_REGISTRY=oif.local/runai-oss
# component  build image (variable)  build script  source folder  binary  test packages ("-" = not used)
RUNAI_PATCH_COMPONENTS=(
  "cluster-sync GO_BUILD_IMAGE build-go.sh runai-cluster/cluster/cluster-sync cluster-sync ./pkg/handlers/parsers/"
  "go-operator GO_BUILD_IMAGE build-go.sh runai-cluster/cluster/go-operator go-operator ./pkg/controller-utils/"
  "frontend NODE_BUILD_IMAGE build-frontend.sh - - -")

register_stage runai-patches runai_patch_rev
stage_runai_patches() {
  local c comp bimg script src bin tests
  if [ "${RUNAI_PATCHES:-}" = none ]; then
    for c in "${RUNAI_PATCH_COMPONENTS[@]}"; do runai_patch_use "${c%% *}" stock; done
    ok "Run:ai runs its stock images (RUNAI_PATCHES=none)"; return 0
  fi
  kc create namespace oif-build --dry-run=client -o yaml | kc apply -f - >> "$LOG"
  local scripts=("$OIF_HOME"/patches/runai/build-*.sh)
  kc -n oif-build create configmap runai-patch-build "${scripts[@]/#/--from-file=}" \
    --dry-run=client -o yaml | kc apply -f - >> "$LOG"
  kc -n oif-build create configmap runai-patches --from-file="$OIF_HOME/patches/runai/$RUNAI_VERSION/" --dry-run=client -o yaml \
    | kc apply -f - >> "$LOG"
  for c in "${RUNAI_PATCH_COMPONENTS[@]}"; do read -r comp bimg script src bin tests <<< "$c"
    if ! ls "$OIF_HOME/patches/runai/$RUNAI_VERSION"/*"$comp"*.patch >/dev/null 2>&1; then
      runai_patch_use "$comp" stock; continue; fi
    BUILD_SCRIPT=$script SRC_DIR=$src BINARY=$bin TEST_PKGS=$tests runai_patch_build "$comp" "${!bimg}"
    runai_patch_use "$comp" patched
  done
  wait_for "Run:ai counts every GPU of the node" 300 15 runai_nodes_total_gpus_ok || warn "Run:ai still counts fewer GPUs than the node offers"
  runai_api nodes | sed 's/^/    /' | tee -a "$TLOG"
}
runai_fetch_resumable() {   # url sha256 dst: download once into the state folder, resuming over a slow or dropping link
  local url=$1 sum=$2 dst=$3 i rc
  [ -s "$dst" ] && [ "$(sha256sum "$dst" | cut -c1-64)" = "$sum" ] && return 0
  mkdir -p "${dst%/*}"; log "downloading ${dst##*/} (resumes if the connection drops)"
  for i in $(seq 1 30); do
    rc=0; curl -fsSL --http1.1 -C - --speed-limit 1024 --speed-time 60 -o "$dst.part" "$url" >> "$LOG" 2>&1 || rc=$?
    [ "$rc" = 0 ] && break
    [ "$rc" = 33 ] && rm -f "$dst.part"   # the server cannot resume (codeload builds the archive on the fly): start again
    [ "$i" = 30 ] && die "cannot download $url (30 attempts); a verified copy placed at $dst is used as is"
    sleep 10
  done
  [ "$(sha256sum "$dst.part" | cut -c1-64)" = "$sum" ] || { rm -f "$dst.part"; die "checksum mismatch for $url (expected $sum)"; }
  mv "$dst.part" "$dst"; ok "${dst##*/} downloaded and verified"
}
runai_image_loaded() {   # image: in containerd (grep reads the whole list: with -q, pipefail sees ctr cut off and fails)
  ctr -n k8s.io images ls -q | grep -xF "$1" >/dev/null
}
runai_patch_comp_rev() {   # component build-image (env SRC_DIR BINARY TEST_PKGS): what decides the image's content
  cat "$OIF_HOME/patches/runai/$RUNAI_VERSION"/*"$1"*.patch \
    | { cat; echo "$2 $SRC_DIR $BINARY $TEST_PKGS $CRANE_VERSION $CRANE_SHA256 $RUNAI_VERSION $RUNAI_SOURCE_SHA256"; } | sha256sum | cut -c1-12
}
runai_patch_build() {   # component build-image (env BUILD_SCRIPT SRC_DIR BINARY TEST_PKGS): Job -> image tarball -> containerd
  local comp=$1 out=$STATE/build/runai img=$RUNAI_PATCH_REGISTRY/$1:$RUNAI_VERSION-oif1 rev
  rev=$(runai_patch_comp_rev "$comp" "$2")
  if [ "$(cat "$out/$comp.rev" 2>/dev/null)" = "$rev" ] && runai_image_loaded "$img"; then
    ok "patched image $img is already built from the same patches ($rev)"; runai_patch_spread "$comp" "$img"; return 0; fi
  runai_fetch_resumable "https://codeload.github.com/dsx-ai-factory/run-ai/tar.gz/refs/tags/$RUNAI_VERSION" \
    "$RUNAI_SOURCE_SHA256" "$STATE/build/src/run-ai-$RUNAI_VERSION.tgz"
  runai_fetch_resumable "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_x86_64.tar.gz" \
    "$CRANE_SHA256" "$STATE/build/src/crane-$CRANE_VERSION.tgz"
  mkdir -p "$out"; rm -f "$out/$comp.tar" "$out/$comp.rev"
  kc -n oif-build delete job "runai-patch-$comp" --ignore-not-found --wait=true >> "$LOG" 2>&1
  export RUNAI_VERSION RUNAI_SOURCE_SHA256 CRANE_VERSION CRANE_SHA256   # the Job template reads them
  COMPONENT=$comp BUILD_IMAGE=$2 BASE_IMAGE=$RUNAI_STOCK_REGISTRY/$comp:$RUNAI_VERSION NEW_IMAGE=$img RUNAI_PATCH_OUT=$out \
    RUNAI_BUILD_SRC=$STATE/build/src RUNAI_BUILD_CACHE=$STATE/build/cache BUILD_NODE=$(this_node) \
    render "$OIF_HOME/platform/runai/patch-build-job.yaml" | kc apply -f - >> "$LOG" || die "build Job for $comp rejected"
  log "building Run:ai $comp with $(cd "$OIF_HOME/patches/runai/$RUNAI_VERSION" && ls ./*"$comp"*.patch | sed 's|./||' | paste -sd' ') (5-20 min; longer on a slow link)"
  # up to 4 h on a slow link; a build error fails the Job sooner
  wait_for "$comp build finished" 14400 15 bash -c \
    "kubectl --kubeconfig $KCFG -n oif-build get job runai-patch-$comp -o jsonpath='{.status.conditions[*].type}' | grep -qE 'Complete|Failed'" || true
  kc -n oif-build logs "job/runai-patch-$comp" 2>&1 | grep -E '^(==|ok|FAIL|---| *Tests|.*passed|.*failed)' | sed 's/^/    /' | tee -a "$TLOG"
  [ "$(kc -n oif-build get job "runai-patch-$comp" -o jsonpath='{.status.succeeded}')" = 1 ] && [ -s "$out/$comp.tar" ] \
    || die "Run:ai $comp build failed (kubectl -n oif-build logs job/runai-patch-$comp)"
  ctr -n k8s.io images import "$out/$comp.tar" >> "$LOG" 2>&1 || die "cannot import the patched $comp image into containerd"
  runai_image_loaded "$img" || die "image $img not found after import"
  echo "$rev" > "$out/$comp.rev"
  RUNAI_PATCH_FRESH="${RUNAI_PATCH_FRESH:-} $comp"   # same tag, new content: runai_patch_use restarts its pods
  ok "patched image $img loaded into containerd"
  runai_patch_spread "$comp" "$img"
}
this_node() { node_name_of "$HOST_IP"; }   # this host's Kubernetes node name
runai_patch_spread() {   # component image: load the patched image on every other node too (Run:ai pods run on any node)
  multi_node || return 0
  # the same image content as here, not just the name: a rebuilt image keeps its tag (T-127: a node with the old
  # frontend under the same tag served a mixed UI that never finished loading)
  local tar=$STATE/build/runai/$1.tar name addr role n=0 digest has
  digest=$(ctr -n k8s.io images ls | awk -v i="$2" '$1 == i {print $3}')
  [ -n "$digest" ] || die "image $2 not in containerd on this node"
  has="sudo ctr -n k8s.io images ls | awk -v i='$2' '\$1 == i {print \$3}' | grep -qxF '$digest'"
  [ -s "$tar" ] || die "no image file $tar to copy to the other nodes"
  while read -r -u 3 name addr role; do
    node_ssh "$addr" "$has" && continue
    NODE_SSH_STDIN=1 node_ssh "$addr" "sudo ctr -n k8s.io images import -" < "$tar" >> "$LOG" 2>&1 || die "cannot load $2 on $name"
    node_ssh "$addr" "$has" || die "$2 missing on $name after loading it"
    n=$((n + 1))
  done 3< <(other_nodes)
  # a node that had another image under this tag still runs it: runai_patch_use restarts the component (T-128)
  [ "$n" -gt 0 ] && RUNAI_PATCH_FRESH="${RUNAI_PATCH_FRESH:-} $1"
  ok "patched image $2 on every node ($n loaded now)"
}
runai_patch_use() {   # component stock|patched: point Run:ai at the image and wait for the rollout
  local comp=$1 reg=$RUNAI_STOCK_REGISTRY tag=$RUNAI_VERSION ns=runai deploy=$1
  [ "$2" = patched ] && { reg=$RUNAI_PATCH_REGISTRY; tag=$RUNAI_VERSION-oif1; }
  case $comp in
    cluster-sync)   # the Run:ai operator owns this deployment: set the image in its RunaiConfig
      if [ "$2" = patched ]; then
        kc -n runai patch runaiconfig runai --type merge -p "{\"spec\":{\"cluster-sync\":{\"image\":{\"registry\":\"$reg\",\"name\":\"$comp\",\"tag\":\"$tag\",\"pullPolicy\":\"IfNotPresent\"}}}}" >> "$LOG" \
          || die "RunaiConfig rejected the $comp image"
      else
        kc -n runai patch runaiconfig runai --type json -p '[{"op":"remove","path":"/spec/cluster-sync/image"}]' >> "$LOG" 2>&1 || true
      fi ;;
    frontend)       # plain Helm deployments: a later helm upgrade of the Run:ai charts puts the stock image back
      ns=runai-backend deploy=runai-backend-frontend
      runai_patch_set_image "$ns" "$deploy" frontend "$reg/$comp:$tag" ;;
    go-operator)
      deploy=runai-operator
      runai_patch_set_image "$ns" "$deploy" runai-go-operator "$reg/$comp:$tag" ;;
  esac
  # a rebuilt image keeps its tag, so the deployment looks unchanged: restart it to load the new image (T-127)
  if [ "$2" = patched ] && [[ " ${RUNAI_PATCH_FRESH:-} " == *" $comp "* ]]; then
    kc -n "$ns" rollout restart deploy "$deploy" >> "$LOG" || die "cannot restart $ns/$deploy for its rebuilt image"
  fi
  wait_for "Run:ai $comp runs the $2 image" 300 10 bash -c \
    "kubectl --kubeconfig $KCFG -n $ns get deploy $deploy -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -qxF '$reg/$comp:$tag' && kubectl --kubeconfig $KCFG -n $ns rollout status deploy/$deploy --timeout=10s" \
    || die "$comp did not roll out the $2 image (kubectl -n $ns describe deploy $deploy)"
}
runai_patch_set_image() {   # namespace deployment container image: set the image; a local image is never pulled
  local ns=$1 dep=$2 ctr=$3 img=$4 policy stock
  # remember the stock pull policy once, so switching back to the stock image restores it
  stock=$(kc -n "$ns" get deploy "$dep" -o jsonpath='{.metadata.annotations.oif\.ai/stock-pull-policy}')
  if [ -z "$stock" ]; then
    stock=$(kc -n "$ns" get deploy "$dep" -o jsonpath="{.spec.template.spec.containers[?(@.name=='$ctr')].imagePullPolicy}")
    kc -n "$ns" annotate deploy "$dep" "oif.ai/stock-pull-policy=${stock:-IfNotPresent}" >> "$LOG"
  fi
  policy=IfNotPresent; [[ $img == "$RUNAI_STOCK_REGISTRY"/* ]] && policy=${stock:-IfNotPresent}
  kc -n "$ns" patch deploy "$dep" --type strategic \
    -p "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"$ctr\",\"image\":\"$img\",\"imagePullPolicy\":\"$policy\"}]}}}}" >> "$LOG" \
    || die "cannot set the image of $ns/$dep"
}
runai_nodes_total_gpus_ok() {   # every node's GPU count in Run:ai equals its nvidia.com/gpu + amd.com/gpu
  local want got; want=$(kc get nodes -o json | python3 -c 'import json,sys; print(sum(int(n["status"]["allocatable"].get(r,0)) for n in json.load(sys.stdin)["items"] for r in ("nvidia.com/gpu","amd.com/gpu")))')
  got=$(runai_api nodes | awk '{s+=$NF} END {print s+0}'); [ "$want" = "$got" ]
}

register_stage runai-quota
stage_runai_quota() {   # T-105 checkpoint: team-a (quota 1 GPU) runs; team-b (quota 0) waits even on a free GPU (over-quota is off by default)
  local a b reason
  runai_api check | sed 's/^/    cluster: /' | tee -a "$TLOG"
  a=$(runai_project team-a 1) || die "project team-a: $a"
  b=$(runai_project team-b 0) || die "project team-b: $b"
  ok "projects team-a (1 GPU, namespace $a) and team-b (0 GPU, namespace $b)"
  export CUDA_SAMPLE_IMAGE
  kc -n "$a" delete pod gpu-quota-test --ignore-not-found --wait=true >/dev/null 2>&1; kc -n "$b" delete pod gpu-quota-test --ignore-not-found --wait=true >/dev/null 2>&1
  # 1. team-b alone, with the GPU free: the quota alone must keep it waiting
  NS=$b NODE_POOL=$(pool_for nvidia) render "$OIF_HOME/platform/runai/quota-test.yaml" | kc apply -f - >> "$LOG" || die "test pod for team-b rejected"
  sleep 45
  [ "$(pod_phase "$b")" = Pending ] || die "team-b's GPU pod is '$(pod_phase "$b")' although its quota is 0 (quota not enforced)"
  reason=$(kc -n "$b" get events --field-selector involvedObject.name=gpu-quota-test -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' | tail -1)
  ok "team-b (quota 0) waits while the GPU is free: ${reason:-pending}"
  # 2. team-a: its quota covers one GPU, it must run
  NS=$a NODE_POOL=$(pool_for nvidia) render "$OIF_HOME/platform/runai/quota-test.yaml" | kc apply -f - >> "$LOG" || die "test pod for team-a rejected"
  wait_for "team-a (quota 1) gets the GPU" 300 5 bash -c "[ \"\$(kubectl --kubeconfig $KCFG -n $a get pod gpu-quota-test -o jsonpath='{.status.phase}')\" = Running ]" \
    || die "team-a's GPU pod did not start (kubectl -n $a describe pod gpu-quota-test)"
  [ "$(pod_phase "$b")" = Pending ] || die "team-b's pod left Pending ($(pod_phase "$b"))"
  ok "team-a runs on $(kc -n "$a" logs gpu-quota-test 2>/dev/null | head -1 | cut -d'(' -f1); team-b still waits"
  kc -n "$a" delete pod gpu-quota-test --wait=true >> "$LOG" 2>&1; kc -n "$b" delete pod gpu-quota-test --wait=true >> "$LOG" 2>&1
  ok "quota test passed; test pods removed (projects team-a and team-b kept)"
}

# T-123 (ADR-017): on several nodes, one Run:ai node pool per GPU vendor, from an oif node label. A project's quota is
# then set per pool, which makes it a per-vendor quota (on one node ADR-015's ResourceQuota does that instead).
VENDOR_LABEL=oif.ai/gpu-vendor
pool_for() { if multi_node; then echo "$1"; else echo default; fi; }   # vendor: the node pool its GPUs are in
runai_project() {   # name gpus: the project with that GPU quota in every vendor's pool (multi-node) or the default pool
  if ! multi_node; then runai_api project "$1" "$2" "$2"; return; fi
  local v q=(); for v in nvidia amd; do [ "$(gpu_count "$v")" -gt 0 ] && q+=("$v=$2"); done
  runai_api project-pools "$1" "${q[@]}"
}
runai_pools_ok() {   # every vendor's pool Ready with all of that vendor's GPUs
  local out v n; out=$(runai_api pools) || return 1
  for v in nvidia amd; do n=$(gpu_count "$v"); [ "$n" -gt 0 ] || continue
    grep -qE "^$v phase=Ready .* gpus $n\$" <<< "$out" || return 1; done
}

register_stage runai-pools
stage_runai_pools() {
  multi_node || { ok "single node: Run:ai's default node pool"; return 0; }
  local name addr kind bdf dev drv host v seen=" "
  while read -r name addr kind bdf dev drv; do
    host=$(on_gpu_node "$addr" hostname)
    [[ $seen == *" $host:"* && $seen != *" $host:$kind "* ]] \
      && { warn "$name has NVIDIA and AMD GPUs: one node cannot be in two pools (ADR-015); it stays in the default pool"
           kc label node "$host" "$VENDOR_LABEL-" >> "$LOG" 2>&1; continue; }
    seen+="$host:$kind "
    kc label node "$host" "$VENDOR_LABEL=$kind" --overwrite >> "$LOG" || die "cannot label node $host"
  done < <(gpu_inventory)
  ok "GPU nodes labelled $VENDOR_LABEL: $(kc get nodes -l "$VENDOR_LABEL" -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.labels.oif\.ai/gpu-vendor} {end}')"
  for v in nvidia amd; do
    [ "$(gpu_count "$v")" -gt 0 ] || continue
    runai_api node-pool "$v" "$VENDOR_LABEL" "$v" | sed 's/^/    /' | tee -a "$TLOG"
    [ "${PIPESTATUS[0]}" = 0 ] || die "Run:ai node pool $v not created"
  done
  wait_for "Run:ai counts each vendor's GPUs in its pool" 300 15 runai_pools_ok \
    || { runai_api pools | sed 's/^/    /' | tee -a "$TLOG"; die "a node pool is not Ready or misses GPUs (Run:ai UI: Resources, Node pools)"; }
  runai_api pools | sed 's/^/    /' | tee -a "$TLOG"
}
stage_after runai-pools runai-verify   # before any project or quota test is created

# T-125 (ADR-032): one job, one vendor. Departments list the GPU pools first, so a workload submitted without a pool
# (the Run:ai UI's default) lands where its GPU type exists; Run:ai's own default is pool "default", which has no GPU
# on several nodes. KAI keeps all pods of a workload in one pool; a pod asking for both vendors is refused at creation.
# T-146 R7 (run-ai#3945): the same order as each workload type's cluster-scope policy, so UI, CLI and API submissions
# get it in departments created after install too. Pods created with kubectl do not read policies; they follow the
# department's order (tested on 3.0.20), so both are set, and a department added later needs this stage again.
one_vendor_rev() { { cat "$OIF_HOME/platform/kubernetes/one-gpu-vendor.yaml"; echo pool-policy; } | sha256sum | cut -c1-12; }
gpu_pool_order() { local v o=(); for v in nvidia amd; do [ "$(gpu_count "$v")" -gt 0 ] && o+=("$v"); done; echo "${o[*]} default"; }
register_stage one-vendor one_vendor_rev
stage_one_vendor() {
  multi_node || { ok "single node: one node pool, nothing to order"; return 0; }
  local order; order=$(gpu_pool_order)
  # shellcheck disable=SC2086   # the pool names are separate arguments
  runai_api pool-order $order | sed 's/^/    /' | tee -a "$TLOG"
  [ "${PIPESTATUS[0]}" = 0 ] || die "the departments' default node pools could not be set"
  # shellcheck disable=SC2086
  runai_api pool-policy $order | sed 's/^/    /' | tee -a "$TLOG"
  [ "${PIPESTATUS[0]}" = 0 ] || die "the cluster policies' default node pools could not be set (Run:ai UI: Policies)"
  ok "workloads without node pools try: ${order// /, }"
  kc apply -f "$OIF_HOME/platform/kubernetes/one-gpu-vendor.yaml" >> "$LOG" || die "policy oif-one-gpu-vendor rejected"
  ok "a pod asking for NVIDIA and AMD GPUs at once is refused (ValidatingAdmissionPolicy oif-one-gpu-vendor)"
}
stage_after one-vendor runai-pools
