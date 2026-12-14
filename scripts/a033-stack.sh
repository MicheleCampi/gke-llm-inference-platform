#!/usr/bin/env bash
# Live A-033, section 3: the GPU stack on the two DRA GPU nodes, then H0.
# On the session's kube context (GKE 1.37, gpu_dra pool), from optim-dev:
# Google's COS driver installer (pinned commit), NVIDIA's DRA driver (chart
# from the pinned commit, values in gpu-dra/stack), DCGM (host engine +
# exporter), the gpu-fault-remediator, and vllm-coldstart-operator from its
# signed OCI chart (OPERATOR_CHART_VERSION and OPERATOR_CHART_DIGEST in ci/gpu-dra.env).
# Prints one line per wait iteration and the H0 verdict as JSON.
#   H0  all GPU_NODES GPU nodes Ready; driver >= 580.65.06; GPU_NODES devices
#       gpu.nvidia.com in ResourceSlices, one per node, each with a uuid; no
#       nvidia.com/gpu in any node's allocatable; dcgm-exporter serves metrics
#       for every device UUID (session 2, F10; amendment 1 of session 3)
# GPU_NODES: 2 (terraform/sessions/a033.tfvars, default) or 1
# (a033-1gpu.tfvars, the one-GPU variant).
set -euo pipefail
cd "$(dirname "$0")/.."
. ci/gpu-dra.env
: "${OPERATOR_CHART_VERSION:?}" "${OPERATOR_CHART_DIGEST:?}"
GPU_NODES=${GPU_NODES:-2}
case $GPU_NODES in 1|2) ;; *) echo "GPU_NODES must be 1 or 2"; exit 1;; esac
k() { kubectl --request-timeout=30s "$@"; }
W=$(mktemp -d)
# The charts are public: pull them anonymously, so stale registry logins on
# the operator's machine cannot turn into a 403 (session 2, F9).
echo '{}' > "$W/config.json"
export HELM_REGISTRY_CONFIG="$W/config.json" DOCKER_CONFIG="$W"
wait_for() { # seconds description command...
  local t0=$SECONDS limit=$1 what=$2; shift 2
  until "$@"; do
    [ $((SECONDS - t0)) -lt "$limit" ] || { echo "TIMEOUT after ${limit}s: $what"; return 1; }
    echo "$(date -u +%T) waiting: $what ($((SECONDS - t0)) s)"; sleep 15
  done
  echo "$(date -u +%T) done: $what ($((SECONDS - t0)) s)"
}
gpu_nodes() { k get nodes -l nvidia.com/gpu.present=true --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l; }
# A node appears in the API about 2 min after its VM starts; none after 10 min
# means the pool did not create one (session 1, 2026-12-13: a pool of 0
# nodes; or a zone stockout: gcloud compute instance-groups managed
# list-errors), so stop early instead of waiting the 30 min clock.
wait_for 600 "$GPU_NODES GPU nodes registered (any status)" sh -c "[ \$(kubectl get nodes -l cloud.google.com/gke-nodepool=gpu-pool --no-headers 2>/dev/null | wc -l) -ge $GPU_NODES ]"
wait_for 1800 "$GPU_NODES GPU nodes Ready" sh -c "[ \$(kubectl get nodes -l nvidia.com/gpu.present=true --no-headers 2>/dev/null | awk '\$2==\"Ready\"' | wc -l) -ge $GPU_NODES ]"

k apply -f "https://raw.githubusercontent.com/GoogleCloudPlatform/container-engine-accelerators/$COS_INSTALLER_COMMIT/$COS_INSTALLER_PATH"
wait_for 900 "driver installer Ready on $GPU_NODES nodes" sh -c "[ \$(kubectl -n kube-system get pods -l k8s-app=nvidia-driver-installer --no-headers 2>/dev/null | awk '\$2==\"1/1\"' | wc -l) -ge $GPU_NODES ]"

git init -q "$W/dra" && git -C "$W/dra" fetch -q --depth 1 https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu "$NVIDIA_DRA_DRIVER_COMMIT" && git -C "$W/dra" checkout -q FETCH_HEAD
helm upgrade --install nvidia-dra-driver-gpu "$W/dra/deployments/helm/nvidia-dra-driver-gpu" \
  --namespace nvidia-dra-driver-gpu --create-namespace -f gpu-dra/stack/nvidia-dra-driver-values.yaml --wait --timeout 10m
wait_for 600 "$GPU_NODES devices gpu.nvidia.com in ResourceSlices" sh -c "[ \$(kubectl get resourceslices -o jsonpath='{range .items[?(@.spec.driver==\"gpu.nvidia.com\")]}{.spec.devices[*].name}{\" \"}{end}' | wc -w) -ge $GPU_NODES ]"

k apply -f gpu-dra/stack/dcgm.yaml
k -n gpu-dra rollout status ds/dcgm --timeout=600s
# The exporter serves metrics for every GPU, read through the API server:
# session 2 had a finished rollout and an exporter that never served one
# (F10). Amendment 1 (session 3): the check reads a sampled field (GPU
# temperature), not DCGM_FI_DEV_XID_ERROR: the exporter leaves out a field
# DCGM holds no value for, and an Xid has a value only after one happened,
# so that line cannot exist before H2's injection.
metric_lines() { for p in $(k -n gpu-dra get pods -l app=dcgm-exporter -o jsonpath='{.items[*].metadata.name}'); do k get --raw "/api/v1/namespaces/gpu-dra/pods/$p:9400/proxy/metrics" 2>/dev/null | grep -E '^DCGM_FI_DEV_GPU_TEMP'; done; }
metrics_ok() { [ "$(metric_lines | wc -l)" -ge "$GPU_NODES" ]; }
wait_for 300 "exporter serves GPU metrics for $GPU_NODES GPU(s)" metrics_ok
{ metric_lines || true; } > "$W/metrics.txt"; cat "$W/metrics.txt"
k apply -k gpu-dra/remediator
k -n gpu-dra rollout status deploy/gpu-fault-remediator --timeout=300s

helm upgrade --install vcso "oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator@$OPERATOR_CHART_DIGEST" \
  --namespace vllm-system --create-namespace --wait --timeout 5m
k -n vllm-system get deploy -o jsonpath='{range .items[*]}{.metadata.name} {.spec.template.spec.containers[0].image}{"\n"}{end}'

# H0
hostengine=$(k -n gpu-dra get pods -l app=dcgm-exporter -o name | head -1)
driver=$(k -n gpu-dra exec "${hostengine#pod/}" -c hostengine -- /usr/local/nvidia/bin/nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1 | tr -d ' ')
k get resourceslices -o json > "$W/slices.json"
k get nodes -o json > "$W/nodes.json"
python3 - "$W/slices.json" "$W/nodes.json" "$driver" "$(gpu_nodes)" "$GPU_NODES" "$W/metrics.txt" <<'PY'
import json, sys
slices = [s for s in json.load(open(sys.argv[1]))["items"] if s["spec"]["driver"] == "gpu.nvidia.com"]
devs = [(s["spec"].get("nodeName"), d["name"], (d.get("attributes") or {}).get("uuid", {}).get("string"))
        for s in slices for d in s["spec"].get("devices", [])]
alloc = [n["metadata"]["name"] for n in json.load(open(sys.argv[2]))["items"] if "nvidia.com/gpu" in n["status"].get("allocatable", {})]
driver, ready, want = sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
ver = tuple(int(x) for x in driver.split(".")) if driver.replace(".", "").isdigit() else (0,)
metrics = open(sys.argv[6]).read()
exported = [d[2] for d in devs if d[2] and ('UUID="%s"' % d[2]) in metrics]
h0 = ready >= want and ver >= (580, 65, 6) and len(devs) == want and len({d[0] for d in devs}) == want and all(d[2] for d in devs) and not alloc and len(exported) == want
print(json.dumps({"h0": h0, "gpu_nodes_ready": ready, "driver": driver, "devices": devs, "nvidia_gpu_allocatable_on": alloc, "metrics_for": exported}))
print("H0 GPU stack without the GKE-managed driver: " + ("holds" if h0 else "refuted"))
sys.exit(0 if h0 else 1)
PY
