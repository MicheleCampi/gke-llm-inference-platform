# gke-llm-inference-platform

[![ci](https://github.com/MicheleCampi/gke-llm-inference-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/MicheleCampi/gke-llm-inference-platform/actions/workflows/ci.yml) [![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/MicheleCampi/gke-llm-inference-platform/badge)](https://scorecard.dev/viewer/?uri=github.com/MicheleCampi/gke-llm-inference-platform)

Terraform-to-GitOps LLM inference platform on GKE: a regional cluster with a
scale-to-zero L4 GPU pool, and an ArgoCD app-of-apps that deploys
[vllm-coldstart-operator](https://github.com/MicheleCampi/vllm-coldstart-operator),
external-secrets and a Grafana Alloy pipeline, serving Qwen2.5-7B-Instruct on
the L4. GCP twin of
[eks-llm-inference-platform](https://github.com/MicheleCampi/eks-llm-inference-platform):
the same operator, deployed through an ArgoCD app-of-apps, on a different cloud.

**What it shows**

- **Terraform on GKE**: a regional cluster with a scale-to-zero L4 pool across
  three zones, flex-start provisioning and a 4 h cap, nodes on a least-privilege
  service account ([Design decisions](#design-decisions)).
- **GitOps**: ArgoCD installed once and then managing itself, sync waves, and
  secrets from Secret Manager through Workload Identity, with no keys in git.
- **Multi-tenancy**: a namespace per team with GPU quota and deny-all
  NetworkPolicy, onboarded by one command and checked in CI ([Teams](#teams)).
- **CI without credentials**: SHA-256-pinned tools, trivy, `kubeconform`
  against the deployed CRDs, 18 broken inputs that must each be rejected,
  and a keyless `terraform plan` on pull requests behind a required reviewer
  ([Continuous integration](#continuous-integration)).
- **Evidence**: end-to-end runs on a real L4 GPU: 2026-06-14 (vLLM v0.11.0,
  recorded below) and 2026-12-07 on the current pins, with latency, capacity
  at the SLO and cost per token ([live A-032](docs/evidence/live-a032-2026-12-07.md)).

**End to end on a real GPU, 2026-06-14**
([evidence](docs/evidence/e2e-2026-06-14/)): six ArgoCD Applications, all
Healthy and all Synced except `monitoring` (see Limits); the `qwen-7b`
VllmService `Ready`, "1/1 replicas ready and warm"; the vLLM pod on the GPU
pool with 0 restarts; a chat completion served (39 prompt + 33 completion
tokens). Then `terraform destroy`: the versioned Terraform state holds 7
resource instances before it and none after it (09:55 UTC), and a later check
of the project found no cluster or VM left. The debugging that got there
is in [docs/phase3-narrative.md](docs/phase3-narrative.md).

**Versions.** That run served `vllm/vllm-openai:v0.11.0` with operator
v0.2.1: a dated measurement, kept as recorded. The pins on `main` are
current: vLLM v0.34.0 (`vllm/vllm-openai`, by digest, the operator's own
default image) and operator 0.23.0, the same releases the
[EKS twin](https://github.com/MicheleCampi/eks-llm-inference-platform) runs
(there on the vLLM CPU image). The operator comes from its signed OCI chart
(`oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator`, image by
digest); CI pins version, digest and SHA-256 and verifies the cosign
signature and SLSA attestation (`ci/verify-operator-chart.sh`). On GKE these
pins are checked in CI, rendered and validated against the operator's CRDs,
and **ran on a real L4 on 2026-12-07** (live A-032,
[evidence](docs/evidence/live-a032-2026-12-07.md)): vLLM v0.34.0 served
Qwen2.5-7B-Instruct on the R580 driver under operator 0.23.0, after the
operator scaled the GPU pool from zero by itself; at the SLO (TTFT p95 <= 1 s,
TPOT p95 <= 100 ms) one L4 holds 2 req/s of 512-in/128-out requests, at
0.76 EUR per million output tokens (GPU node price); sequential decode
56.7 ms per token against 61.9 ms on v0.11.0 in November (similar, not
identical prompts). One finding was fixed before spending: vLLM v0.34.0 is
CUDA 13.0 and needs the R580 driver, while GKE's `DEFAULT` driver for the L4
is R535, so the GPU pool asks for `LATEST`. Hypotheses, stops and commands:
[docs/runbooks/live-a032.md](docs/runbooks/live-a032.md).

## Architecture

    Terraform (GCS backend)
      ├── VPC + subnet          regional routing, private Google access
      └── modules/gke-gpu       regional GKE cluster, Workload Identity
            ├── system-pool     e2-standard-2, 1 node: ArgoCD, operator, Alloy
            └── gpu-pool        g2-standard-4 + 1 L4, 0..1 nodes, tainted nvidia.com/gpu
    ArgoCD (installed once with Helm, then managing itself)
      root  (argocd/root-app.yaml, wave -2)  ->  argocd/apps/
        ├── argocd                    chart argo-cd 9.5.21        wave -1
        ├── external-secrets          chart 2.6.0                 wave -1
        ├── monitoring                SA, SecretStore, ExternalSecret  wave 0
        ├── vllm-coldstart-operator   chart 0.23.0 (OCI, signed)   wave 0
        └── alloy                     chart 1.10.0 -> Grafana Cloud wave 1
      tenants/<team>/  namespace, GPU ResourceQuota, LimitRange, deny-all NetworkPolicy

## Teams

Each team gets a namespace `team-<name>` from `tenants/<name>/`: a GPU
ResourceQuota, a LimitRange, and a default-deny ingress NetworkPolicy that
admits only its own namespace, plus `monitoring` and `vllm-system` on TCP 8000.
GKE enforces it through Dataplane V2 (`ADVANCED_DATAPATH`). A team's workloads
live in `teams/<name>/`, delivered by its own Argo CD Application.

Onboarding is one command and one pull request:
`python3 ci/new-team.py <name> [--gpu N]`. CI runs `ci/check-tenancy.py`,
which fails if a team lacks its quota, its LimitRange or the deny-all policy.

## Design decisions

- **No secrets in git, no service-account keys.** Nodes run with
  `GKE_METADATA`; external-secrets reads GCP Secret Manager as the GCP service
  account `eso-grafana-reader` through Workload Identity, bound to the
  Kubernetes service account `monitoring/eso-grafana`.
  [`monitoring/grafana-secret.yaml`](monitoring/grafana-secret.yaml) holds
  references only; the credentials reach the cluster as a Secret that
  external-secrets creates at runtime.
- **Scale-to-zero GPU pool.** `gpu-pool` runs 0 to 1 nodes in total across
  `us-central1-a/b/c`, the three L4 zones of the region: the autoscaler takes
  the first zone with L4 capacity (`location_policy = "ANY"`), so a stockout
  in one zone does not block scale-up. A stockout in every zone does: on
  2026-10-24 all L4 zones of europe-west4 (a, b, c) and of europe-west1 (b, c)
  were exhausted and the Pod stayed Pending, so the cluster moved to
  us-central1; after a stockout there too it moved to us-east1 (#31, 2026-11-04). There, during the 2026-11-08 drill, no L4 node came up (GCE out of resources in us-east1-c and -d), so it moved back to us-central1, the only region where this platform has obtained an L4 node (2026-10-25 and 2026-10-27); the on-demand L4 SKU is the same for both regions. On a stockout in every zone the scale-up stays queued (the Pod shows
  FailedScaleUp events while it waits): the pool uses flex-start provisioning
  (on-demand price), and `max_run_duration = "14400s"` stops the GPU node
  after 4 h. It carries the taint `nvidia.com/gpu=present:NoSchedule`.
  GKE runs the ExtendedResourceToleration admission controller, so a Pod that
  requests `nvidia.com/gpu` gets the toleration without declaring it
  ([GKE docs](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/gpus)).
- **ArgoCD manages itself** after a one-time Helm install
  ([`argocd/apps/argocd.yaml`](argocd/apps/argocd.yaml)): non-HA, the chart's
  defaults, UI through `kubectl port-forward` only, no public IP.
- **Sync waves order the platform**: ArgoCD and external-secrets first, then the
  secret plumbing and the operator, then Alloy.
- **Engine arguments as quoted strings** in the Application's Helm values:
  `helm --set` would turn `8192` and `0.90` into numbers, and the operator's
  CRD types `extraArgs` as an array of strings.
- **Ephemeral by design**: `deletion_protection = false` so `terraform
  destroy` can delete the cluster; the enabled APIs survive a destroy
  (`disable_on_destroy = false`).
- **Least privilege for nodes and control plane.** Both pools run as a
  dedicated service account holding only
  `roles/container.defaultNodeServiceAccount`, the role GKE documents as the
  minimum for nodes, instead of the Compute Engine default service account.
  The control plane accepts connections only from the cluster's nodes and from
  the CIDRs passed in `authorized_networks` at apply time, none by default, so
  no operator address is kept in the repository. The subnet exports sampled
  VPC flow logs, and the cluster carries resource labels.

## Findings from the real-GPU run

Until this run the operator's CI had only exercised a GPU-less placeholder
(`gpu=0`, a pause image) on kind; it had never started a real vLLM Pod on a
GPU. On GKE, each fix exposed the next assumption
([narrative](docs/phase3-narrative.md)):

1. **RuntimeClass.** The operator hardcoded `runtimeClassName: nvidia`; GKE has
   no such RuntimeClass and the API server rejected the Pod. Fixed in operator
   v0.2.0: the field is optional and unset on GKE.
2. **Invocation.** The model was passed through environment variables the
   vLLM image does not read. Fixed in v0.2.0: an explicit `vllm serve <model>`
   command, plus `extraArgs` for engine tuning.
3. **Dynamic linker.** vLLM failed with `libcuda.so.1: cannot open shared
   object file`: GKE mounts the driver under `/usr/local/nvidia/lib64`, and the
   vLLM image does not look there. Fixed in v0.2.1, which sets
   `LD_LIBRARY_PATH` on GPU Pods.
4. **Rolling update on one GPU.** The new Pod waited for the GPU held by the
   old, crash-looping one; deleting the old Pod freed it.
5. **external-secrets 2.6.0** needs a dedicated service account referenced by
   `serviceAccountRef` in the SecretStore (commit `3265f60`).
6. **CRD drift.** The API server drops three CRD fields the chart declares as
   empty arrays; `ignoreDifferences` targets exactly those paths
   (commit `b1ab78d`).

## Continuous integration

Every push to `main` and every pull request runs
[`ci/install-tools.sh`](ci/install-tools.sh) and then
[`ci/validate.sh`](ci/validate.sh), the same two scripts a reviewer runs
locally:

    bash ci/install-tools.sh && bash ci/validate.sh

No cloud credentials, no Terraform state, no cluster. What it checks:

- **Pinned inputs.** Each tool is downloaded at the version in the lock of
  [inference-platform-ci](https://github.com/MicheleCampi/inference-platform-ci)
  (fetched at a tag that must resolve to the commit pinned in
  [`ci/platform-ci.env`](ci/platform-ci.env)) and rejected if its SHA-256
  differs. The
  Helm charts are checked against their package hash, and the operator is
  fetched at the tag ArgoCD deploys, which must resolve to a fixed commit
  ([`ci/versions.env`](ci/versions.env)). The chart versions and the tag must
  equal what the ArgoCD Applications deploy, or the run fails.
- **Terraform**: `fmt -check`, `init -backend=false -lockfile=readonly`,
  `validate`, and a check that the cluster module declares GKE's managed
  collection for Prometheus off.
- **IaC misconfigurations**: trivy on the Terraform that git would commit,
  with its checks pinned by OCI digest. Accepted findings are listed in
  [`.trivyignore`](.trivyignore), each with a reason and an expiry date, and
  the run fails if one of them is no longer reported.
- **Manifests**: `kubeconform -strict` against JSON schemas generated from the
  CRDs of the deployed chart versions, keeping only the API versions they
  serve; built-in kinds against `kubernetes-json-schema` at a fixed commit.
- **Operator values**: the Helm values in
  [`argocd/apps/operator.yaml`](argocd/apps/operator.yaml) are rendered with
  the operator's chart, and the `VllmService` that comes out is validated
  against its CRD. A number where the CRD wants a string, the failure
  described under Design decisions, is rejected here instead of by the API
  server.
- **Secrets and workflow**: gitleaks on the full history, actionlint on the
  workflow.

**Self-test.** A check that cannot fail proves nothing, so every run also
feeds in 18 broken inputs and requires each to be rejected for the reason
named, among them: a number in `extraArgs`, an unknown field in a
`VllmService`, a `SecretStore` at an API version the chart does not serve
(`v1beta1`), an unformatted Terraform file, a cluster without resource
labels, a token in a file, a team that may edit its own quota, an operator
image by tag, managed Prometheus turned on, and a GPU driver default other
than `LATEST` (CUDA 13 images need the R580 driver). If one is
accepted, or rejected for another reason, the run fails.

The validation workflow uses one action, `actions/checkout`, pinned by commit,
with `contents: read` permissions.

**Plan on pull requests, without keys.**
[`plan.yml`](.github/workflows/plan.yml) runs `terraform plan` against the real
state on pull requests to `main`, and writes it to the run summary. GitHub's
OIDC token is exchanged through Workload Identity Federation for a read-only
service account that has no key. The pool admits a token only from this
repository, matched by its numeric repository and owner IDs, and only from a
job in the `terraform-plan` environment, whose runs wait for a required
reviewer's approval. The service account holds `browser`,
`compute.networkViewer`, `container.clusterViewer` and
`iam.serviceAccountViewer` on the project and `storage.objectViewer` on the
state bucket only; `init` runs with the lock read-only and `plan` with
`-lock=false`, since the identity cannot write the lock. The identity is defined
in [`bootstrap/ci-identity`](bootstrap/ci-identity/), a Terraform root of its
own with its own state, so a `terraform destroy` of the cluster leaves it in
place. The plan workflow adds `google-github-actions/auth`, pinned by commit.

## Bootstrap (one-time, out of band)

The state bucket, the Grafana Cloud secret and the CI identity are created
once, outside the cluster's Terraform root, and survive `terraform destroy`:
see [docs/bootstrap.md](docs/bootstrap.md).

## Run it

    # The CIDR that may reach the control plane; it is not kept in the repository
    export TF_VAR_authorized_networks='[{cidr_block="YOUR_IP/32",display_name="operator"}]'
    cd terraform && terraform init && terraform apply && cd ..
    gcloud container clusters get-credentials capstone-inference \
      --region us-central1 --project PROJECT_ID

    # ArgoCD, once; from here on it manages itself
    # chart version from argocd/apps/argocd.yaml, helm pull with retry, then root-app
    scripts/bootstrap-argocd.sh

    # after every signed tag: root is pinned to a tag and cannot follow the next one
    scripts/promote-tag.sh vX.Y.Z

    # ArgoCD reads this public repository over HTTPS: no deploy key, no secret.
    # A private repository would use a GitHub App, its key in Secret Manager via external-secrets.

    # stop the meter: targeted. The ESO service account and its secret read grant survive;
    # the Workload Identity binding depends on the cluster, is destroyed with it and comes back on the next apply
    T='-target=module.gke_gpu -target=google_compute_subnetwork.subnet -target=google_compute_network.vpc'
    # authorized_networks has no default value: pass a list of objects, e.g.
    # export TF_VAR_authorized_networks='[{cidr_block="203.0.113.7/32",display_name="me"}]'
    cd terraform && terraform plan -destroy $T -out=destroy.tfplan  # read the list first
    # apply only the plan that was read, and only if it deletes exactly 8 resources
    test "$(terraform show -json destroy.tfplan | jq '[.resource_changes[] | select(.change.actions == ["delete"])] | length')" = 8 \
      && terraform apply destroy.tfplan

See [docs/upgrade-and-dr.md](docs/upgrade-and-dr.md) for upgrades and disaster recovery.

## Limits

- The platform charts (argo-cd 9.5.21, external-secrets 2.6.0, alloy 1.10.0)
  are behind the EKS twin (external-secrets 2.15.0, alloy 1.16.0): Renovate
  is configured here but has not opened a pull request yet. Only vLLM and the
  operator are on current releases.
- `monitoring` is OutOfSync while Healthy: in the run of 2026-06-14 and again
  on 2026-12-07 (A-032), now located on the `ExternalSecret
  grafana-cloud-credentials`; the `ignoreDifferences` of commit `e9fd20e`
  does not cover it. Open.
- One GPU node and the default rolling-update strategy: finding 4 can recur.
- Lab profile: non-HA ArgoCD, a single-zone system pool.
- The [bootstrap](docs/bootstrap.md) is outside Terraform, except the CI identity, a Terraform
  root applied by hand.
- Alloy ships the operator's metrics to Grafana Cloud; there are no alerting
  rules or dashboards in this repository.
- GKE's managed collection for Prometheus is declared off, since Alloy is the
  only metrics pipeline: nothing here turned it on, yet in the run of
  2026-10-27 its collectors ran on both nodes, and that run was billed for
  Prometheus samples ingested. The change passes
  `terraform validate`, trivy and the CI self-test, but has not been applied
  to a live cluster yet.
- The hardening of 2026-10-03 (node service account, control-plane authorized
  networks, explicit `disable-legacy-endpoints`, flow logs, labels) passes
  `terraform validate`, trivy and the CI self-test, but has not been applied
  to a live cluster yet.
- The plan job has run only against an empty state, with the cluster destroyed:
  its read-only roles have not yet been exercised by a refresh of live
  resources.
- Tenancy (namespaces, quotas, NetworkPolicy, Dataplane V2) passes
  `terraform validate`, trivy and the CI self-test, but has not been applied
  to a live cluster yet. There is no identity per team: RBAC per team needs
  Google Groups for RBAC.
- Two trivy findings are accepted, each with a reason and an expiry, in
  [`.trivyignore`](.trivyignore): nodes that are not private (GCP-0059),
  since private nodes need Cloud NAT to pull the vLLM image and the model
  weights; and project-wide service-account roles for the CI apply identity
  (GCP-0011), to be scoped to the accounts Terraform creates once the first
  apply from CI proves the role set.

## License

Apache-2.0
