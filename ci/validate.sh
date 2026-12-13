#!/usr/bin/env bash
# Static validation of the platform, run identically in CI and locally:
#   bash ci/install-tools.sh && bash ci/validate.sh
# No cloud credentials, no Terraform state, no cluster.
#
# Part 1 checks the repository. Part 2 is a self-test: each negative case
# must be rejected, and for the reason named, or the run fails. A check that
# cannot fail proves nothing.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
CI_BIN=${CI_BIN:-$ROOT/.ci-bin}
export PATH="$CI_BIN:$CI_BIN/venv/bin:$PATH"
. ci/versions.env
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0
. ci/platform-ci.env
# The helpers (pass, check, expect_reject, same, tag_is) and the Kubernetes
# schema pins come from inference-platform-ci, installed by
# ci/install-tools.sh. Without them every check would be undefined and fail
# would stay 0, so a missing file stops the run here instead of letting it
# report success.
for f in lib.sh versions.env; do
  . "$CI_BIN/platform-ci/$f" || { echo "no $CI_BIN/platform-ci/$f: run bash ci/install-tools.sh first" >&2; exit 1; }
done

echo "== shared CI files at the commit pinned in ci/platform-ci.env"
same platform-ci-commit "$(git -C "$CI_BIN/platform-ci" rev-parse HEAD)" "$PLATFORM_CI_COMMIT"

echo "== pins match what ArgoCD deploys"
same pin-argocd-chart   "$(yq '.spec.sources[0].targetRevision' argocd/apps/argocd.yaml)"         "$ARGOCD_CHART_VERSION"
same pin-eso-chart      "$(yq '.spec.source.targetRevision' argocd/apps/external-secrets.yaml)"   "$ESO_CHART_VERSION"
same pin-operator-chart "$(yq '.spec.source.targetRevision' argocd/apps/operator.yaml)"           "$VCSO_CHART_VERSION"
same pin-operator-repo  "$(yq '.spec.source.repoURL + "/" + .spec.source.chart' argocd/apps/operator.yaml)" ghcr.io/michelecampi/charts/vllm-coldstart-operator

gmp_off() { # main.tf -> fails unless monitoring_config declares managed_prometheus off
  awk '/^  monitoring_config \{$/{m=1} m && /^    managed_prometheus \{$/{p=1} p && /^      enabled = false$/{ok=1} /^  \}$/{m=0; p=0} END{exit !ok}' "$1" \
    || { echo "managed_prometheus is not declared off in $1"; return 1; }
}

drv_latest() { # variables.tf -> fails unless gpu_driver_version defaults to LATEST (CUDA 13 needs R580)
  awk '/^variable "gpu_driver_version" \{$/{v=1} v && /^  default     = "LATEST"$/{ok=1} v && /^\}$/{v=0} END{exit !ok}' "$1" \
    || { echo "gpu_driver_version does not default to LATEST in $1"; return 1; }
}

dra_off() { # variables.tf -> fails unless gpu_dra defaults to false (the device-plugin pool stays the default)
  awk '/^variable "gpu_dra" \{$/{v=1} v && /^  default     = false$/{ok=1} v && /^\}$/{v=0} END{exit !ok}' "$1" \
    || { echo "gpu_dra does not default to false in $1"; return 1; }
}

echo "== live A-032 verdicts: the summarizer's own self-test"
check ladder-summary-self-test python3 ci/ladder-summary.py --self-test

echo "== terraform"
check tf-fmt      sh -c "terraform -chdir=terraform fmt -check -recursive -diff && terraform -chdir=bootstrap fmt -check -recursive -diff"
check tf-init     terraform -chdir=terraform init -backend=false -lockfile=readonly -input=false -no-color
check tf-validate terraform -chdir=terraform validate -no-color
check tf-managed-prometheus-off gmp_off terraform/modules/gke-gpu/main.tf
check tf-gpu-driver-latest drv_latest terraform/modules/gke-gpu/variables.tf
check tf-gpu-dra-off-module dra_off terraform/modules/gke-gpu/variables.tf
check tf-gpu-dra-off-root dra_off terraform/variables.tf
check tf-session-a033 grep -qx 'gpu_dra            = true' terraform/sessions/a033.tfvars
check tf-session-a033-1gpu sh -c "grep -qx 'gpu_dra            = true' terraform/sessions/a033-1gpu.tfvars && grep -qx 'max_gpu_nodes      = 1' terraform/sessions/a033-1gpu.tfvars"
same tf-gpu-driver-not-overridden "$(grep -c gpu_driver_version terraform/main.tf || true)" 0
check bootstrap-init     terraform -chdir=bootstrap/ci-identity init -backend=false -lockfile=readonly -input=false -no-color
check bootstrap-validate terraform -chdir=bootstrap/ci-identity validate -no-color

echo "== IaC misconfigurations (trivy; checks pinned by digest, exceptions in .trivyignore)"
TRIVY=(trivy config --quiet --cache-dir "$W/trivy-cache" --checks-bundle-repository "$TRIVY_CHECKS")
trivy_fail_ids() { # dir -> sorted IDs of failed checks, with no ignore file
  "${TRIVY[@]}" --ignorefile "" --format json -o "$W/trivy-ids.json" "$1" >/dev/null 2>&1 &&
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(sorted({m["ID"] for r in d.get("Results") or [] for m in r.get("Misconfigurations") or [] if m["Status"] == "FAIL"})))' "$W/trivy-ids.json"
}
# Scan exactly what git would commit: tracked files plus new ones not ignored.
# A working tree can hold ignored files, such as a saved plan, whose config
# snapshot trivy would scan as well.
IAC="$W/iac"; mkdir -p "$IAC" && git ls-files -co --exclude-standard terraform bootstrap | tar -cf - -T - | tar -xf - -C "$IAC"
check trivy "${TRIVY[@]}" --exit-code 1 --ignorefile .trivyignore "$IAC"
# An exception that is no longer needed fails the run instead of lingering.
same trivy-exceptions-still-needed "$(trivy_fail_ids "$IAC")" "$(grep -o -E '^[A-Z]+-[0-9]+' .trivyignore | sort -u | paste -sd' ')"

echo "== schemas from the CRDs of the deployed versions (served versions only)"
cat > "$W/served.py" <<'PY'
import sys, yaml
out = []
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "CustomResourceDefinition" and d["metadata"]["name"] in sys.argv[1:]:
        d["spec"]["versions"] = [v for v in d["spec"]["versions"] if v.get("served")]
        out.append(d)
assert len(out) == len(sys.argv[1:]), f"found {len(out)} of {len(sys.argv[1:])} CRDs"
yaml.safe_dump_all(out, sys.stdout)
PY
pull() { # name repo version sha256
  helm pull "$1" --repo "$2" --version "$3" -d "$W" >/dev/null &&
  [ "$(sha256sum "$W/$1-$3.tgz" | cut -d' ' -f1)" = "$4" ]
}
check chart-argocd pull argo-cd https://argoproj.github.io/argo-helm "$ARGOCD_CHART_VERSION" "$ARGOCD_CHART_SHA256"
check chart-eso    pull external-secrets https://charts.external-secrets.io "$ESO_CHART_VERSION" "$ESO_CHART_SHA256"
# The operator chart ArgoCD deploys, from GHCR at the pinned SHA-256 (the tag
# and the signature are checked by ci/verify-operator-chart.sh), unpacked to
# $W/op/chart for the schema and render checks.
pull_oci() { # name oci-ref version sha256
  helm pull "$2" --version "$3" -d "$W" >/dev/null &&
  [ "$(sha256sum "$W/$1-$3.tgz" | cut -d' ' -f1)" = "$4" ]
}
check chart-operator pull_oci vllm-coldstart-operator oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator "$VCSO_CHART_VERSION" "$VCSO_CHART_SHA256"
mkdir -p "$W/op" && tar xzf "$W/vllm-coldstart-operator-$VCSO_CHART_VERSION.tgz" -C "$W/op" 2>/dev/null && mv "$W/op/vllm-coldstart-operator" "$W/op/chart"
helm template argocd "$W/argo-cd-$ARGOCD_CHART_VERSION.tgz" 2>/dev/null | python3 "$W/served.py" applications.argoproj.io appprojects.argoproj.io > "$W/crd-argo.yaml"
helm template eso "$W/external-secrets-$ESO_CHART_VERSION.tgz" 2>/dev/null | python3 "$W/served.py" secretstores.external-secrets.io externalsecrets.external-secrets.io > "$W/crd-eso.yaml"
python3 "$W/served.py" vllmservices.inference.michelecampi.dev fleetservices.inference.michelecampi.dev < "$W/op/chart/crds/crd.yaml" > "$W/crd-op.yaml"
for g in argoproj.io:argo external-secrets.io:eso inference.michelecampi.dev:op; do
  mkdir -p "$W/schemas/${g%%:*}" && (cd "$W/schemas/${g%%:*}" && python3 "$CI_BIN/openapi2jsonschema.py" "$W/crd-${g##*:}.yaml" >/dev/null)
done
(cd "$W/schemas" && find . -name '*.json' | sort | sed 's/^/  /')
KC=(kubeconform -strict -summary -kubernetes-version "$K8S_SCHEMA_VERSION"
    -schema-location "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$K8S_SCHEMA_COMMIT/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json"
    -schema-location "$W/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")

echo "== manifests"
check manifests "${KC[@]}" argocd/root-app.yaml argocd/apps/*.yaml monitoring/*.yaml tenants/*/*.yaml teams/*/*.yaml
grep -h Summary "$W/manifests.log" | sed 's/^/  /'

echo "== tenancy: each team is confined to its namespace and has a GPU quota"
check tenancy python3 ci/check-tenancy.py .

echo "== bridge output: a FleetService rendered by model-promotion-bridge is accepted"
check bridge-fleetservice "${KC[@]}" ci/fixtures/bridge-fleetservice.yaml
mkdir -p "$W/fleet" && cp -r argocd tenants teams "$W/fleet/" && cp ci/fixtures/bridge-fleetservice.yaml "$W/fleet/teams/demo/"
check bridge-fleetservice-tenancy python3 ci/check-tenancy.py "$W/fleet"

echo "== operator values, rendered with the operator chart"
# valuesObject, as ArgoCD reads it (until this release the check read
# .helm.values, which the Application does not set, and rendered the chart
# defaults). The chart declares kubeVersion >=1.34: render it for the
# Kubernetes version the schemas are pinned to.
yq '.spec.source.helm.valuesObject' argocd/apps/operator.yaml > "$W/op-values.yaml"
same operator-values-read "$(yq '.reporter.enabled' "$W/op-values.yaml")" true
OPK=(--kube-version "$K8S_SCHEMA_VERSION")
check operator-render sh -c "helm template vllm-coldstart-operator '$W/op/chart' ${OPK[*]} -f '$W/op-values.yaml' > '$W/op-render.yaml'"
check operator-values "${KC[@]}" "$W/op-render.yaml"
grep -h Summary "$W/operator-values.log" | sed 's/^/  /'
# The published chart runs the operator image by digest, never a moving tag.
img_by_digest() { [[ $1 =~ ^ghcr\.io/michelecampi/vllm-coldstart-operator:${VCSO_CHART_VERSION//./\\.}@sha256:[0-9a-f]{64}$ ]] || { echo "not pinned by digest: $1"; return 1; }; }
opimg=$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$W/op-render.yaml")
check operator-image-by-digest img_by_digest "$opimg"
echo "  $opimg"
same operator-no-example "$(yq 'select(.kind == "VllmService") | .metadata.name' "$W/op-render.yaml" | wc -l)" 0

echo "== alloy configuration, validated by the alloy that runs it"
yq '.spec.source.helm.values' argocd/apps/alloy.yaml | yq '.alloy.configMap.content' > "$W/alloy.alloy"
ALLOY=(docker run --rm -v "$W:/c:ro" "$ALLOY_IMAGE" validate)
check alloy-config "${ALLOY[@]}" /c/alloy.alloy

echo "== secrets in the full history"
check gitleaks gitleaks git --redact --no-banner .

echo "== workflows"
check actionlint actionlint

echo "== self-test: each case must be rejected for the reason named"
# The example service (off in production) carries the negative cases.
helm template x "$W/op/chart" "${OPK[@]}" --set example.enabled=true > "$W/op-example.yaml"
yq '.example.enabled = true | .example.spec.extraArgs[1] = 8192' "$W/op/chart/values.yaml" > "$W/neg-values.yaml"
helm template x "$W/op/chart" "${OPK[@]}" -f "$W/neg-values.yaml" > "$W/neg-values-render.yaml"
expect_reject neg-number-in-helm-values "extraArgs/1': got number, want string" "${KC[@]}" "$W/neg-values-render.yaml"
yq 'select(.kind=="VllmService") | .spec.gpuz = 1' "$W/op-example.yaml" > "$W/neg-unknown.yaml"
expect_reject neg-unknown-field "additional properties 'gpuz' not allowed" "${KC[@]}" "$W/neg-unknown.yaml"
yq '(select(.kind=="SecretStore") | .apiVersion) = "external-secrets.io/v1beta1"' monitoring/grafana-secret.yaml > "$W/neg-v1beta1.yaml"
expect_reject neg-unserved-api-version "could not find schema for SecretStore" "${KC[@]}" "$W/neg-v1beta1.yaml"
cp -r terraform "$W/tf" && sed -i -E 's/^  default     = ("[^"]*")$/  default = \1/' "$W/tf/variables.tf"
cmp -s terraform/variables.tf "$W/tf/variables.tf" && { echo "FAIL neg-terraform-format: mutation changed nothing"; exit 1; }
expect_reject neg-terraform-format "variables.tf" terraform -chdir="$W/tf" fmt -check -recursive
cp -r "$IAC/terraform" "$W/tf-nolabels" && sed -i '/^  resource_labels = var.resource_labels$/d' "$W/tf-nolabels/modules/gke-gpu/main.tf"
expect_reject neg-iac-misconfiguration "GCP-0051" "${TRIVY[@]}" --exit-code 1 --ignorefile .trivyignore "$W/tf-nolabels"
mkdir -p "$W/leak" && printf 'token = "ghp_%s"\n' "$(head -c 300 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 36)" > "$W/leak/config.txt"
expect_reject neg-secret "leaks found: 1" gitleaks dir --redact --no-banner "$W/leak"
mkdir -p "$W/neg-ten1" "$W/neg-ten2" && cp -r argocd tenants teams "$W/neg-ten1/" && cp -r argocd tenants teams "$W/neg-ten2/"
yq -i '(select(.kind=="AppProject") | .spec.namespaceResourceWhitelist) += [{"group": "", "kind": "ResourceQuota"}]' "$W/neg-ten1/argocd/apps/team-demo.yaml"
expect_reject neg-team-may-edit-quota "team project may manage ResourceQuota" python3 ci/check-tenancy.py "$W/neg-ten1"
yq -i '.metadata.namespace = "vllm-system"' "$W/neg-ten2/teams/demo/qwen-7b.yaml"
expect_reject neg-team-other-namespace "targets namespace vllm-system" python3 ci/check-tenancy.py "$W/neg-ten2"
mkdir -p "$W/neg-ten3" "$W/neg-ten4" && cp -r argocd tenants teams "$W/neg-ten3/" && cp -r argocd tenants teams "$W/neg-ten4/"
rm "$W/neg-ten3/tenants/demo/limitrange.yaml"
expect_reject neg-team-no-limitrange "has no LimitRange with CPU/memory defaults" python3 ci/check-tenancy.py "$W/neg-ten3"
yq -i 'del(.spec.hard["requests.cpu"])' "$W/neg-ten4/tenants/demo/quota.yaml"
expect_reject neg-quota-no-cpu "quota does not cap CPU and memory" python3 ci/check-tenancy.py "$W/neg-ten4"
mkdir -p "$W/neg-ten5" "$W/neg-ten6" && cp -r argocd tenants teams "$W/neg-ten5/" && cp -r argocd tenants teams "$W/neg-ten6/"
rm "$W/neg-ten5/tenants/demo/rbac.yaml"
expect_reject neg-team-no-identity "has no RoleBinding of a team Role" python3 ci/check-tenancy.py "$W/neg-ten5"
yq -i '(select(.kind == "Role") | .rules[] | select(.resources[0] == "networkpolicies") | .verbs) += ["update"]' "$W/neg-ten6/tenants/demo/rbac.yaml"
expect_reject neg-role-edits-policy "may change networkpolicies" python3 ci/check-tenancy.py "$W/neg-ten6"
yq '(select(.kind=="VllmService") | .spec.objective.percentile) = 100' teams/demo/qwen-7b.yaml > "$W/neg-objective.yaml"
expect_reject neg-objective-out-of-range "99.9" "${KC[@]}" "$W/neg-objective.yaml"
yq '.spec.gpu = 1' ci/fixtures/bridge-fleetservice.yaml > "$W/neg-fleet-gpu.yaml"
expect_reject neg-fleet-gpu-outside-template "additional properties 'gpu' not allowed" "${KC[@]}" "$W/neg-fleet-gpu.yaml"
expect_reject neg-operator-image-by-tag "not pinned by digest" img_by_digest "ghcr.io/michelecampi/vllm-coldstart-operator:$VCSO_CHART_VERSION"

sed 's/prometheus.scrape "vllm"/prometheus.scrapez "vllm"/' "$W/alloy.alloy" > "$W/neg-alloy.alloy"
expect_reject neg-alloy-component "validation failed" "${ALLOY[@]}" /c/neg-alloy.alloy
sed 's/^      enabled = false$/      enabled = true/' terraform/modules/gke-gpu/main.tf > "$W/neg-gmp-main.tf"
expect_reject neg-managed-prometheus-on "managed_prometheus is not declared off" gmp_off "$W/neg-gmp-main.tf"
sed 's/^  default     = "LATEST"$/  default     = "DEFAULT"/' terraform/modules/gke-gpu/variables.tf > "$W/neg-drv-variables.tf"
expect_reject neg-gpu-driver-default "gpu_driver_version does not default to LATEST" drv_latest "$W/neg-drv-variables.tf"

sed 's/^  default     = false$/  default     = true/' terraform/variables.tf > "$W/neg-dra-variables.tf"
expect_reject neg-gpu-dra-default "gpu_dra does not default to false" dra_off "$W/neg-dra-variables.tf"

echo; if [ "$fail" = 0 ]; then echo "RESULT: all checks passed"; else echo "RESULT: failed"; fi
exit "$fail"
