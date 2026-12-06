# Operator 0.22.0 from its signed OCI chart (2026-12-06)

Change (pull request #64): `argocd/apps/operator.yaml` moves from the Git tag
v0.18.0 to `oci://ghcr.io/michelecampi/charts/vllm-coldstart-operator`
0.22.0, the chart the operator's release workflow publishes, signed and
attested (operator ADR-0032). Same source as the EKS twin (eks #129). CI on
GitHub-hosted runners, cost 0; nothing ran on GKE (no cluster).

## Pins (`ci/versions.env`)

| Pin | Value |
|---|---|
| chart version | 0.22.0 (= Application `targetRevision`) |
| chart manifest digest | `sha256:6eeb27f48dac2f35528729813e9ba38c31ef8968905610f2d9eef7a9c95b1b50` |
| chart .tgz SHA-256 | `a912a1d81636fb2d4415cf8759c24d3d6e67d1a5fdb2a1d67548fe8e3c41d6ea` |
| image the chart runs | `ghcr.io/michelecampi/vllm-coldstart-operator:0.22.0@sha256:6dc1757bf048b9665868cbcdddb63dd0717594555f65a845baa4d05480713783` |

## Results

**Signature** (`ci` / job `operator-chart`, run 47658820938, job 146111397464,
`ci/verify-operator-chart.sh`): tag 0.22.0 resolves to the pinned digest;
cosign verifies the keyless signature of exactly
`release-image.yml@refs/tags/v0.22.0`; the SLSA attestation verifies; another
signer and a main-branch identity are refused.

**Validate** (job 146111397213): `pin-operator-chart`, `pin-operator-repo`,
`chart-operator` (SHA-256), `operator-values-read` (reporter on: the deployed
values are read), `operator-render` and `operator-values` against the chart's
CRDs, `operator-image-by-digest`, `operator-no-example`; negatives
`neg-number-in-helm-values`, `neg-unknown-field`, `neg-operator-image-by-tag`
rejected for the reason named. "RESULT: all checks passed".

## Found on the way

Until this change `validate` read `.spec.source.helm.values` for the operator,
while the Application sets `valuesObject`: the render checked the chart
defaults (example service on, reporter off), not what Argo CD deploys. Fixed,
with a check that the values were read.

## Limits

The operator 0.19.0-0.22.0 changes (optional CRD fields; serving pods roll
once for `--shutdown-timeout 5`) are validated statically here and run on
kind in the operator's own CI and in the EKS twin; not on an L4. The L4
measurement in the README stays dated (vLLM v0.11.0, operator v0.2.1).
Argo CD does not verify chart signatures at sync: the check is a CI gate on
the pinned digest, re-run every Monday.
