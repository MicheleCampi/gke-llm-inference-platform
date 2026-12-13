#!/usr/bin/env bash
# Drill of live A-033's GPU stack, no GPU (cost 0): the pinned sources
# resolve to their commits, the NVIDIA DRA driver chart renders with our
# values (image, health-check gate, driver root, tolerations), and the
# images are pulled and their digests printed for pinning; the DCGM tools
# the runbook uses (nv-hostengine, dcgmi test --inject) are looked for in
# the exporter image and in the pinned DCGM image. Fails on a source that
# does not resolve, a chart that renders wrong, a DCGM image that is not the
# release the exporter is built for, or a digest that is not the pin (F10).
set -euo pipefail
cd "$(dirname "$0")/.."
. ci/gpu-dra.env
W=$(mktemp -d)
fetch() { # repo commit dir
  git init -q "$3" && git -C "$3" fetch -q --depth 1 "https://github.com/$1" "$2" && git -C "$3" checkout -q FETCH_HEAD
  [ "$(git -C "$3" rev-parse HEAD)" = "$2" ] || { echo "$1 is not at $2" >&2; exit 1; }
}
fetch GoogleCloudPlatform/container-engine-accelerators "$COS_INSTALLER_COMMIT" "$W/cea"
grep -q -- '--version=latest' "$W/cea/$COS_INSTALLER_PATH" && echo "installer: $COS_INSTALLER_PATH asks for the latest driver"
grep -q 'cloud.google.com/gke-gpu-driver-version' "$W/cea/$COS_INSTALLER_PATH" && echo "installer: skips nodes with a GKE-managed driver"
fetch kubernetes-sigs/dra-driver-nvidia-gpu "$NVIDIA_DRA_DRIVER_COMMIT" "$W/dra"
git -C "$W/dra" fetch -q --depth 1 https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu "refs/tags/$NVIDIA_DRA_DRIVER_TAG:refs/tags/$NVIDIA_DRA_DRIVER_TAG"
[ "$(git -C "$W/dra" rev-parse "$NVIDIA_DRA_DRIVER_TAG^{commit}")" = "$NVIDIA_DRA_DRIVER_COMMIT" ] || { echo "tag $NVIDIA_DRA_DRIVER_TAG moved" >&2; exit 1; }
helm template nvidia-dra-driver-gpu "$W/dra/deployments/helm/nvidia-dra-driver-gpu" -n nvidia-dra-driver-gpu \
  -f gpu-dra/stack/nvidia-dra-driver-values.yaml > "$W/dra.yaml"
python3 - "$W/dra.yaml" "$NVIDIA_DRA_DRIVER_IMAGE" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
images = sorted({c["image"] for d in docs for c in (d.get("spec", {}).get("template", {}).get("spec", {}).get("containers") or [])})
text = open(sys.argv[1]).read()
print("chart images:", images)
checks = {
    "image is the pinned tag and digest": any(i.split("@")[0] == sys.argv[2] and "@sha256:" in i for i in images),
    "health-check gate on": "NVMLDeviceHealthCheck=true" in text,
    "driver root /home/kubernetes/bin/nvidia": "/home/kubernetes/bin/nvidia" in text,
    "tolerates nvidia.com/gpu": "nvidia.com/gpu" in text,
}
for k, v in checks.items():
    print(("PASS " if v else "FAIL ") + k)
sys.exit(0 if all(checks.values()) else 1)
PY
fetch NVIDIA/dcgm-exporter "$DCGM_EXPORTER_COMMIT" "$W/dcgmx"
grep -q '^DCGM_FI_DEV_XID_ERROR,' "$W/dcgmx/etc/default-counters.csv" && echo "exporter: default counters publish DCGM_FI_DEV_XID_ERROR"
digest() { docker pull -q "$1" > /dev/null && docker image inspect "$1" --format '{{index .RepoDigests 0}}'; }
echo "digest: $(digest "$NVIDIA_DRA_DRIVER_IMAGE")"
echo "digest: $(digest "$DCGM_EXPORTER_IMAGE")"
tools() { docker run --rm --entrypoint "" "$1" sh -c 'for b in nv-hostengine dcgmi dcgm-exporter; do printf "%s=%s " $b "$(command -v $b || echo none)"; done; echo' 2>/dev/null || echo "no shell in $1"; }
echo "tools in $DCGM_EXPORTER_IMAGE: $(tools "$DCGM_EXPORTER_IMAGE")"
# F10 (A-033 session 2): the host engine must be the DCGM release the
# exporter is built for, and the DaemonSet must run exactly the pins.
want=$(sed -n 's/^DCGM_VERSION=//p' "$W/dcgmx/hack/versions.env")
tag=${DCGM_IMAGE##*:}
fails=0
pass() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
pass "DCGM image $tag is the exporter's DCGM $want" '[[ $tag == "$want"-* ]]'
img=$DCGM_IMAGE
got=$(digest "$img")
echo "digest: $got"
pass "DCGM image digest is the pinned $DCGM_DIGEST" '[ "${got#*@}" = "$DCGM_DIGEST" ]'
got=$(docker image inspect "$DCGM_EXPORTER_IMAGE" --format '{{index .RepoDigests 0}}')
pass "exporter image digest is the pinned $DCGM_EXPORTER_DIGEST" '[ "${got#*@}" = "$DCGM_EXPORTER_DIGEST" ]'
pass "dcgm.yaml runs the pinned DCGM image" 'grep -qx "          image: $DCGM_IMAGE@$DCGM_DIGEST" gpu-dra/stack/dcgm.yaml'
pass "dcgm.yaml runs the pinned exporter image" 'grep -qx "          image: $DCGM_EXPORTER_IMAGE@$DCGM_EXPORTER_DIGEST" gpu-dra/stack/dcgm.yaml'
pass "dcgm.yaml has no critical priority class (F8)" '! grep -q "priorityClassName: system-" gpu-dra/stack/dcgm.yaml'
echo "tools in $img: $(tools "$img")"
docker run --rm --entrypoint dcgmi "$img" test --help 2>&1 | grep -E -- '--inject|-f, --field|-v, --value' | sed 's/^/dcgmi test: /'
[ "$fails" = 0 ] || { echo "$fails drill check(s) failed"; exit 1; }
