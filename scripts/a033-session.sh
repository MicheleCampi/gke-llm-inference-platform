#!/usr/bin/env bash
# Live A-033, sections 4-6: H1-H7 on the session cluster, after
# scripts/a033-stack.sh printed H0 holds. Run under nohup with a log (the
# runbook gives the line); one line per wait iteration, one JSON result
# line at the end; exits non-zero if any hypothesis is refuted. Thresholds
# are the runbook's, written before the session.
#   H1  model served from a DRA claim on a real GPU: Ready within 1200 s,
#       claim allocated a gpu.nvidia.com device, nvidia-smi -L in the pod
#       lists exactly that one GPU (its UUID), first request 200
#   H2  Xid 79 injected into DCGM on that GPU reads in dcgm-exporter
#       (DCGM_FI_DEV_XID_ERROR 79 for its UUID) within 30 s
#   H3  the remediator's NoExecute DeviceTaintRule for that device within
#       30 s of H2's reading, eviction requested within 60 s of injection
#   H4  replacement on the other GPU, Ready and 200 within 600 s of injection
#   H5  probe failures only between the old pod leaving the endpoints and
#       the replacement Ready; failed seconds reported against 36 s
#   H6  Xid 79 on the second GPU: Ready=False with "pods unschedulable:"
#       within 60 s of the replacement's eviction
#   H7  rules deleted and both injections reset to 0: Ready and 200
#       within 600 s
# GPU_NODES=1 (the one-GPU variant, terraform/sessions/a033-1gpu.tfvars;
# Google refused a second L4): H4 and H5 are not run, since there is no
# other GPU; H6 is read right after H3's eviction (the replacement cannot
# be placed on the tainted, only device), and H7 resets the one injection.
# The probe's failed seconds from the injection to the repair are reported.
set -euo pipefail
cd "$(dirname "$0")/.."
GPU_NODES=${GPU_NODES:-2}
case $GPU_NODES in 1|2) ;; *) echo "GPU_NODES must be 1 or 2"; exit 1;; esac
k() { kubectl --request-timeout=30s "$@"; }
NS=a033
SVC=qwen
MODEL=Qwen/Qwen2.5-0.5B-Instruct
REV=7ae557604adf67be50417f59c2c2f167def9a775
IMAGE=$(sed -n 's/^ *image: "\{0,1\}\(vllm\/vllm-openai:[^"]*\)"\{0,1\}$/\1/p' teams/demo/qwen-7b.yaml | head -1)
[[ $IMAGE == *@sha256:* ]] || { echo "vLLM image not pinned by digest: $IMAGE"; exit 1; }
# The probe runs on a small Python image (the remediator's, pinned by digest),
# not the 10 GB vLLM image: session 3 waited ~8 min for the client's pull
# while the model came up, so H1's clock started late (amendment 2).
CLIENT_IMAGE=$(sed -n 's/^ *image: \(gcr.io\/distroless\/python3[^ ]*\)$/\1/p' gpu-dra/remediator/deploy.yaml | head -1)
[[ $CLIENT_IMAGE == *@sha256:* ]] || { echo "client image not pinned by digest: $CLIENT_IMAGE"; exit 1; }
k create namespace "$NS" --dry-run=client -o yaml | k apply -f -
t_apply=$SECONDS
k apply -f - <<YAML
apiVersion: inference.michelecampi.dev/v1alpha1
kind: VllmService
metadata: {name: $SVC, namespace: $NS}
spec:
  model: $MODEL
  replicas: 1
  warmupStrategy: Eager
  image: $IMAGE
  gpu: 1
  cpu: "2"
  memory: 10Gi
  healthPath: /health
  deviceClassName: gpu.nvidia.com
  extraArgs: ["--revision", "$REV", "--tokenizer-revision", "$REV", "--max-model-len", "2048"]
YAML
k run client -n "$NS" --image="$CLIENT_IMAGE" --labels="inference.michelecampi.dev/client=$SVC" --restart=Never \
  --command -- python3 -c '
import json, sys, time, urllib.request
body = json.dumps({"model": sys.argv[1], "prompt": "Kubernetes is", "max_tokens": 8}).encode()
while True:
    t = time.time()
    try:
        code = urllib.request.urlopen(urllib.request.Request("http://'"$SVC"':8000/v1/completions", body, {"Content-Type": "application/json"}), timeout=10).status
    except Exception as e:
        code = getattr(e, "code", 0)
    print(json.dumps({"t": round(t, 1), "code": code}), flush=True)
    time.sleep(max(0.0, 1.0 - (time.time() - t)))
' "$MODEL"
k wait -n "$NS" --for=condition=Ready pod/client --timeout=900s

phase() { k get vllmservice "$SVC" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true; }
message() { k get vllmservice "$SVC" -n "$NS" -o jsonpath='{.status.message}' 2>/dev/null || true; }
ready_cond() { k get vllmservice "$SVC" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true; }
pod_name() { k get pods -n "$NS" -l app="$SVC" --field-selector=status.phase!=Failed -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' 2>/dev/null | head -1; }
served() { [ "$(k exec -n "$NS" client -- python3 -c '
import sys, urllib.request, json
b = json.dumps({"model": sys.argv[1], "prompt": "Kubernetes is", "max_tokens": 8}).encode()
try: print(urllib.request.urlopen(urllib.request.Request("http://'"$SVC"':8000/v1/completions", b, {"Content-Type": "application/json"}), timeout=20).status)
except Exception as e: print(getattr(e, "code", 0))' "$MODEL" 2>/dev/null || echo 0)" = 200 ]; }
wait_ready() { local t0=$SECONDS p; while [ $((SECONDS - t0)) -lt "$1" ]; do p=$(phase); echo "  $(date -u +%T) $((SECONDS - t0)) s phase=${p:-none} pod=$(pod_name)" >&2; if [ "$p" = Ready ] && served; then echo $((SECONDS - t0)); return 0; fi; sleep 10; done; echo -1; }
# driver/pool/device and uuid of a pod's claim
device_of() { k get resourceclaims -n "$NS" -o json | python3 -c '
import json, sys
for c in json.load(sys.stdin)["items"]:
    if sys.argv[1] in [o["name"] for o in c["metadata"].get("ownerReferences", [])]:
        for r in (c.get("status", {}).get("allocation") or {}).get("devices", {}).get("results", []):
            print("/".join((r["driver"], r["pool"], r["device"]))); break' "$1"; }
uuid_of() { k get resourceslices -o json | python3 -c '
import json, sys
drv, pool, dev = sys.argv[1].split("/")
for s in json.load(sys.stdin)["items"]:
    if s["spec"]["driver"] == drv and s["spec"]["pool"]["name"] == pool:
        for d in s["spec"]["devices"]:
            if d["name"] == dev: print(d["attributes"]["uuid"]["string"])' "$1"; }
node_of() { k get pod -n "$NS" "$1" -o jsonpath='{.spec.nodeName}'; }
dcgm_pod_on() { k -n gpu-dra get pods -l app=dcgm-exporter --field-selector "spec.nodeName=$1" -o jsonpath='{.items[0].metadata.name}'; }
inject() { k -n gpu-dra exec "$(dcgm_pod_on "$1")" -c hostengine -- dcgmi test --host 127.0.0.1 --inject --gpuid 0 -f 230 -v "$2"; }
xid_seen() { # node uuid -> the exporter's last Xid for that GPU (through the API server, as H0 reads it)
  k get --raw "/api/v1/namespaces/gpu-dra/pods/$(dcgm_pod_on "$1"):9400/proxy/metrics" 2>/dev/null |
    awk -v u="UUID=\"$2\"" '/^DCGM_FI_DEV_XID_ERRORS?\{/ && index($0, u) {print int($NF); exit}'; }
unplaceable() { # seconds since $1 until Ready=False with the scheduler's reason, or -1
  local t0=$SECONDS
  while [ $((SECONDS - t0)) -lt 120 ]; do
    msg=$(message) rc=$(ready_cond); echo "  $((SECONDS - t0)) s Ready=${rc:-none} message=${msg:0:160}" >&2
    if [ "$rc" = False ] && [[ $msg == *"pods unschedulable:"* ]]; then echo $((SECONDS - t0)); return 0; fi; sleep 5
  done; echo -1; }
rule_for() { k get devicetaintrules -o jsonpath='{range .items[*]}{.spec.deviceSelector.driver}/{.spec.deviceSelector.pool}/{.spec.deviceSelector.device} {.spec.taint.effect}{"\n"}{end}' | awk -v d="$1" '$1==d{print $2}'; }

echo "== H1: the model serves from a DRA claim on a real GPU"
# H1's clock starts at the VllmService apply (amendment 2), not after the client.
h1_ready=-1; if [ "$(wait_ready 1200)" -ge 0 ]; then h1_ready=$((SECONDS - t_apply)); fi
pod1=$(pod_name); dev1=$(device_of "$pod1"); uuid1=$(uuid_of "$dev1"); node1=$(node_of "$pod1")
smi=$(k exec -n "$NS" "$pod1" -- nvidia-smi -L 2>/dev/null || true)
ngpu=$(echo "$smi" | grep -c '^GPU ' || true)
echo "pod $pod1 device=$dev1 uuid=$uuid1 node=$node1 nvidia-smi: $smi"
h1=false; if [ "$h1_ready" -ge 0 ] && [ "${dev1%%/*}" = gpu.nvidia.com ] && [ "$ngpu" = 1 ] && [[ $smi == *"$uuid1"* ]]; then h1=true; fi
[ "$h1_ready" -ge 0 ] || { echo "H1 refuted: not Ready in 1200 s; stop here (runbook: diagnosis, then teardown)"; exit 1; }

echo "== H2-H5: Xid 79 injected on $uuid1 ($node1)"
t_inj=$SECONDS; t_inj_epoch=$(date +%s)
inject "$node1" 79
seen_s=-1 rule_s=-1 rule_eff="" evict_s=-1
while [ $((SECONDS - t_inj)) -lt 120 ]; do
  [ "$seen_s" -ge 0 ] || { [ "$(xid_seen "$node1" "$uuid1")" = 79 ] && seen_s=$((SECONDS - t_inj)) && echo "  $seen_s s exporter reads Xid 79"; }
  [ "$rule_s" -ge 0 ] || { rule_eff=$(rule_for "$dev1"); [ -n "$rule_eff" ] && rule_s=$((SECONDS - t_inj)) && echo "  $rule_s s rule $rule_eff on $dev1"; }
  if [ "$evict_s" -lt 0 ] && [ -n "$(k get pod -n "$NS" "$pod1" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || echo gone)" ]; then evict_s=$((SECONDS - t_inj)); echo "  $evict_s s eviction requested"; fi
  [ "$seen_s" -ge 0 ] && [ "$rule_s" -ge 0 ] && [ "$evict_s" -ge 0 ] && break
  sleep 1
done
h2=false; [ "$seen_s" -ge 0 ] && [ "$seen_s" -le 30 ] && h2=true
h3=false; [ "$rule_s" -ge 0 ] && [ "$rule_eff" = NoExecute ] && [ $((rule_s - seen_s)) -le 30 ] && [ "$evict_s" -ge 0 ] && [ "$evict_s" -le 60 ] && h3=true
msg="" rc="" dev2="" node2="" recover_s=-1 h4=false
if [ "$GPU_NODES" = 1 ]; then
echo "== H6 (one GPU): the replacement has no healthy device"
says_s=$(unplaceable)
h6=false; [ "$evict_s" -ge 0 ] && [ "$says_s" -ge 0 ] && [ "$says_s" -le 60 ] && h6=true
msg=$(message)
else
h4_ready=$(wait_ready 600); recover_s=-1; [ "$h4_ready" -ge 0 ] && recover_s=$((SECONDS - t_inj))
pod2=$(pod_name); dev2=$(device_of "$pod2"); uuid2=$(uuid_of "$dev2"); node2=$(node_of "$pod2")
echo "replacement $pod2 on $dev2 ($node2), Ready+200 ${recover_s} s after the injection"
h4=false; [ "$recover_s" -ge 0 ] && [ "$recover_s" -le 600 ] && [ -n "$dev2" ] && [ "$dev2" != "$dev1" ] && h4=true

echo "== H6: Xid 79 on the second GPU $uuid2 ($node2)"
inject "$node2" 79
t6=$SECONDS gone6_s=-1
while [ $((SECONDS - t6)) -lt 300 ]; do
  if [ -n "$(k get pod -n "$NS" "$pod2" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || echo gone)" ]; then gone6_s=$((SECONDS - t6)); break; fi; sleep 2
done
says_s=$(unplaceable)
h6=false; [ "$gone6_s" -ge 0 ] && [ "$says_s" -ge 0 ] && [ "$says_s" -le 60 ] && h6=true
msg=$(message)
fi

echo "== H7: repair (human): rules deleted, injections reset"
t7=$SECONDS
inject "$node1" 0; [ -z "$node2" ] || inject "$node2" 0
k delete devicetaintrules -l app.kubernetes.io/managed-by=gpu-fault-remediator
h7_ready=$(wait_ready 600); repair_s=-1; [ "$h7_ready" -ge 0 ] && repair_s=$((SECONDS - t7))
h7=false; [ "$repair_s" -ge 0 ] && [ "$repair_s" -le 600 ] && h7=true
t_end_epoch=$(date +%s)

k logs -n "$NS" client > a033-probe.jsonl
k -n gpu-dra logs deploy/gpu-fault-remediator > a033-remediator.jsonl
python3 - a033-probe.jsonl "$t_inj_epoch" "$h1" "$h1_ready" "$dev1" "$uuid1" "$h2" "$seen_s" "$h3" "$rule_s" "$evict_s" \
  "$h4" "$recover_s" "$dev2" "$h6" "$says_s" "$msg" "$h7" "$repair_s" "$GPU_NODES" "$t_end_epoch" <<'PY'
import json, sys
(probe, t_inj, h1, h1_ready, dev1, uuid1, h2, seen_s, h3, rule_s, evict_s,
 h4, recover_s, dev2, h6, says_s, msg, h7, repair_s, gpus, t_end) = sys.argv[1:]
t_inj, one = float(t_inj), gpus == "1"
rows = [json.loads(l) for l in open(probe) if l.startswith("{")]
after = [r for r in rows if t_inj <= r["t"] <= (float(t_end) if one else t_inj + float(recover_s if int(recover_s) >= 0 else 600))]
failed = [r for r in after if r["code"] != 200]
before = [r for r in rows if r["t"] < t_inj]
first_fail = min((r["t"] for r in failed), default=None)
last_fail = max((r["t"] for r in failed), default=None)
# H5: failures sit in one window (from the first to the last failure no 200
# in between), so the outage is the gap between the endpoints, not scatter.
inside = [r for r in after if first_fail is not None and first_fail <= r["t"] <= last_fail]
h5 = not [r for r in before if r["code"] != 200 and r["t"] > before[-1]["t"] - 60] if before else True
h5 = h5 and all(r["code"] != 200 for r in inside)
res = {"h1": h1 == "true", "h1_ready_s": int(h1_ready), "device_1": dev1, "uuid_1": uuid1,
       "h2": h2 == "true", "seen_s": int(seen_s), "h3": h3 == "true", "rule_s": int(rule_s), "evict_s": int(evict_s),
       "h4": h4 == "true", "recover_s": int(recover_s), "device_2": dev2,
       "h5": h5, "failed_s": len(failed), "budget_s": 36, "outage_window_s": round(last_fail - first_fail + 1, 1) if failed else 0,
       "h6": h6 == "true", "says_s": int(says_s), "message": msg[:300], "h7": h7 == "true", "repair_s": int(repair_s),
       "probe_requests": len(rows), "gpu_nodes": int(gpus)}
if one:  # no other GPU: H4/H5 not run; failed_s spans injection to repair
    res["h4"] = res["h5"] = None
print(json.dumps(res))
names = {"h1": "served from a DRA claim on a real GPU", "h2": "injected Xid read by DCGM <= 30 s",
         "h3": "remediator NoExecute rule <= 30 s, eviction <= 60 s, no human", "h4": "replacement on the other GPU, 200 <= 600 s",
         "h5": "outage in one window, failed seconds vs 36 s budget reported", "h6": "no healthy GPU: Ready=False with the reason <= 60 s",
         "h7": "repair: 200 <= 600 s"}
if one:
    names = {k: v for k, v in names.items() if k not in ("h4", "h5")}
    names["h6"] = "only GPU tainted: Ready=False with the reason <= 60 s"
for k, v in names.items():
    print("%s %s: %s" % (k.upper(), v, "holds" if res[k] else "refuted"))
sys.exit(0 if all(res[k] for k in names) else 1)
PY
