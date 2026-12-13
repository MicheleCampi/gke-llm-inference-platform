#!/usr/bin/env bash
# gpu-fault-remediator on kind, before live A-033 (cost 0). On the current
# kube context: Kubernetes 1.37 with the DRA example driver advertising two
# simulated GPUs (gpu.example.com) on one node. A fake dcgm-exporter
# (label app=dcgm-exporter in gpu-dra) serves DCGM_FI_DEV_XID_ERROR (the name
# dcgm-exporter 4.9.0 gives DCGM field 230) for the
# two device UUIDs and takes injections over HTTP; a workload Deployment
# holds one device through a ResourceClaimTemplate.
#   K1  a fatal Xid (79) on the workload's GPU: the remediator creates a
#       NoExecute DeviceTaintRule for exactly that device within 30 s
#   K2  the workload's eviction is requested within 60 s of the injection
#   K3  its replacement is allocated the other device, never the faulty one,
#       and is Running within 120 s of the injection
#   K4  a non-fatal Xid (13) on the other GPU creates no rule in 30 s
# Prints one JSON line; exits non-zero if any of K1-K4 is refuted.
set -euo pipefail
: "${PY_IMAGE:?}"
cd "$(dirname "$0")/.."
k() { kubectl --request-timeout=30s "$@"; }
NS=gpu-dra
WS=work
k create namespace "$NS"
k create namespace "$WS"

read -r UUID0 UUID1 < <(k get resourceslices -o json | python3 -c '
import json, sys
d = [x for s in json.load(sys.stdin)["items"] if s["spec"]["driver"] == "gpu.example.com" for x in s["spec"]["devices"]]
print(" ".join(x["attributes"]["uuid"]["string"] for x in sorted(d, key=lambda x: x["name"])[:2]))')
echo "devices: gpu-0 $UUID0, gpu-1 $UUID1"

# Fake exporter: GET /metrics, POST /inject?uuid=..&xid=..
k -n "$NS" create configmap fake-exporter --from-literal=server.py='
import http.server, os, urllib.parse
xid = {u: 0 for u in os.environ["UUIDS"].split()}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = "".join("DCGM_FI_DEV_XID_ERROR{gpu=\"%d\",UUID=\"%s\"} %d\n" % (i, u, v) for i, (u, v) in enumerate(xid.items())).encode()
        self.send_response(200); self.send_header("Content-Type", "text/plain"); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        xid[q["uuid"][0]] = int(q["xid"][0])
        self.send_response(204); self.end_headers()
http.server.ThreadingHTTPServer(("", 9400), H).serve_forever()
'
k apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: fake-exporter
  namespace: $NS
  labels: {app: dcgm-exporter}
spec:
  containers:
    - name: exporter
      image: $PY_IMAGE
      args: ["/app/server.py"]
      env: [{name: UUIDS, value: "$UUID0 $UUID1"}]
      ports: [{containerPort: 9400}]
      volumeMounts: [{name: code, mountPath: /app}]
  volumes: [{name: code, configMap: {name: fake-exporter}}]
---
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: one-gpu
  namespace: $WS
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly: {deviceClassName: gpu.example.com, allocationMode: ExactCount, count: 1}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: work
  namespace: $WS
spec:
  replicas: 1
  selector: {matchLabels: {app: work}}
  template:
    metadata: {labels: {app: work}}
    spec:
      terminationGracePeriodSeconds: 5
      resourceClaims: [{name: gpu, resourceClaimTemplateName: one-gpu}]
      containers:
        - name: work
          image: $PY_IMAGE
          args: ["-c", "import time; time.sleep(10**9)"]
          resources: {claims: [{name: gpu}]}
YAML
k -n "$NS" wait --for=condition=Ready pod/fake-exporter --timeout=180s
k -n "$WS" rollout status deploy/work --timeout=180s
k apply -k gpu-dra/remediator
k -n "$NS" rollout status deploy/gpu-fault-remediator --timeout=180s

pod_of() { k -n "$WS" get pods -l app=work -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | head -1; }
device_of() { # pod -> device name of its claim
  k -n "$WS" get resourceclaims -o json | python3 -c '
import json, sys
for c in json.load(sys.stdin)["items"]:
    if sys.argv[1] in [o["name"] for o in c["metadata"].get("ownerReferences", [])]:
        for r in (c.get("status", {}).get("allocation") or {}).get("devices", {}).get("results", []):
            print(r["device"]); break' "$1"; }
pod1=$(pod_of); dev1=$(device_of "$pod1")
if [ "$dev1" = gpu-0 ]; then bad=$UUID0 other_uuid=$UUID1 other=gpu-1; else bad=$UUID1 other_uuid=$UUID0 other=gpu-0; fi
echo "workload $pod1 on $dev1"

k -n "$NS" port-forward pod/fake-exporter 19400:9400 > /dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf localhost:19400/metrics > /dev/null && break; sleep 1; done
inject() { curl -sf -X POST "localhost:19400/inject?uuid=$1&xid=$2"; }
rules() { k get devicetaintrules -o jsonpath='{range .items[*]}{.metadata.name} {.spec.deviceSelector.device} {.spec.taint.effect}{"\n"}{end}'; }

echo "== K1-K3: Xid 79 on $dev1"
t0=$SECONDS; inject "$bad" 79
rule_s=-1 rule_dev="" evict_s=-1 repl_s=-1 dev2=""
while [ $((SECONDS - t0)) -lt 120 ]; do
  r=$(rules)
  if [ "$rule_s" -lt 0 ] && [ -n "$r" ]; then rule_s=$((SECONDS - t0)); rule_dev=$(echo "$r" | awk 'NR==1{print $2"/"$3}'); echo "  $rule_s s rule: $r"; fi
  if [ "$evict_s" -lt 0 ] && { ! k -n "$WS" get pod "$pod1" > /dev/null 2>&1 || [ -n "$(k -n "$WS" get pod "$pod1" -o jsonpath='{.metadata.deletionTimestamp}')" ]; }; then evict_s=$((SECONDS - t0)); echo "  $evict_s s eviction requested"; fi
  p=$(pod_of)
  if [ -n "$p" ] && [ "$p" != "$pod1" ] && [ "$(k -n "$WS" get pod "$p" -o jsonpath='{.status.phase}')" = Running ]; then repl_s=$((SECONDS - t0)); dev2=$(device_of "$p"); echo "  $repl_s s replacement $p on $dev2"; break; fi
  sleep 2
done
nrules=$(rules | grep -c . || true)

echo "== K4: Xid 13 (not fatal) on $other"
inject "$other_uuid" 13
sleep 30
nrules4=$(rules | grep -c . || true)
k -n "$NS" logs deploy/gpu-fault-remediator --tail=20

python3 - "$rule_s" "$rule_dev" "$dev1" "$nrules" "$evict_s" "$repl_s" "$dev2" "$nrules4" <<'PY'
import json, sys
rule_s, rule_dev, dev1, nrules, evict_s, repl_s, dev2, nrules4 = sys.argv[1:]
rule_s, nrules, evict_s, repl_s, nrules4 = map(int, (rule_s, nrules, evict_s, repl_s, nrules4))
k = {
    "k1": 0 <= rule_s <= 30 and nrules == 1 and rule_dev == dev1 + "/NoExecute",
    "k2": 0 <= evict_s <= 60,
    "k3": 0 <= repl_s <= 120 and dev2 not in ("", dev1),
    "k4": nrules4 == nrules,
}
print(json.dumps(dict(k, rule_s=rule_s, rule=rule_dev, device_1=dev1, evict_s=evict_s, replacement_s=repl_s, device_2=dev2, rules_after_k4=nrules4)))
names = {"k1": "fatal Xid -> NoExecute rule on that device only, <= 30 s", "k2": "eviction requested <= 60 s",
         "k3": "replacement on the other device, Running <= 120 s", "k4": "non-fatal Xid -> no rule in 30 s"}
for key, text in names.items():
    print("%s %s: %s" % (key.upper(), text, "holds" if k[key] else "refuted"))
sys.exit(0 if all(k.values()) else 1)
PY
