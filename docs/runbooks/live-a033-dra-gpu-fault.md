# Live A-033: GPUs through DRA, an injected GPU fault and the measured recovery (DRAFT)

**Status: draft for review. Nothing here runs until Michele approves the
cap of BUDGET row B-012 (platform-notes `registro/BUDGET.md`, GCP
section), and until the zero-cost preparation of section 0 is merged and
green.**

One short paid session, two L4 GPUs on GKE, one question: **when a GPU
fails, does the platform notice it from the GPU's own telemetry, move the
model to the healthy GPU by itself, and how long is the outage?** The same
chain is proven at zero cost on kind with simulated devices
(vllm-coldstart-operator 0.27.0, ADR-0037, evidence
`docs/evidence/dra-2026-12-13.md`: eviction at once, replacement serving
120 s after the taint). What kind cannot show: a real GPU driver and DRA
driver (`gpu.nvidia.com`), NVIDIA's telemetry (DCGM), the fault raised by
an automatic rule instead of by hand, two nodes, and the cold start of a
model on a real GPU.

## Scope

In:

- GKE Standard on the **RAPID** channel, Kubernetes **1.37** (DeviceTaintRule
  `resource.k8s.io/v1` is GA in 1.37; RAPID default 1.37.3-gke.1094000 on
  2026-12-10, to re-read in preflight).
- A GPU pool of **two `g2-standard-4` nodes, one L4 each, in one zone**,
  fixed size, on-demand (flex-start needs autoscaling and the cluster
  autoscaler with DRA needs the `cloud.google.com/gke-nvidia-gpu-dra-driver`
  label: both out of scope), `gpu-driver-version=disabled`, labels
  `gke-no-default-nvidia-gpu-device-plugin=true` and
  `nvidia.com/gpu.present=true` (GKE "Prepare GKE infrastructure for DRA
  workloads").
- The NVIDIA driver from Google's COS installer DaemonSet (R580 branch,
  `latest`: the vLLM image is CUDA 13, F0 of A-032), pinned by commit.
- NVIDIA's DRA driver from its Helm chart, pinned, `nvidiaDriverRoot`
  `/home/kubernetes/bin/nvidia/`, with the alpha `NVMLDeviceHealthCheck`
  gate on (it taints a device `NoSchedule` on a fatal Xid or a lost GPU; it
  never evicts).
- DCGM: `nv-hostengine` and `dcgm-exporter` as DaemonSets on the GPU
  nodes, pinned by digest; the exporter's metrics reach Grafana Cloud
  through Alloy (the SLO dashboard gets a GPU row: Xid, temperature,
  utilisation, memory).
- **gpu-fault-remediator** (new, section 0): reads the exporter on every GPU
  node every 5 s; on a fatal Xid it writes a `NoExecute` DeviceTaintRule for
  that GPU (matched to the ResourceSlice device by UUID) and an Event; it
  never deletes a rule (repair is human, H7).
- One VllmService, `deviceClassName: gpu.nvidia.com`, Qwen2.5-0.5B-Instruct
  at revision `7ae5576` (the kind model: the question is the recovery, not
  the model), operator 0.27.0 from its signed OCI chart, one replica.
- A probe client in the cluster, 1 request per second through the Service,
  for the whole session.

Out, said in the evidence: a real hardware fault (the Xid is **injected
into DCGM**, `dcgmi test --inject`; the GPU stays healthy, so the NVIDIA
DRA driver's own NVML health check is expected to see nothing: that is
recorded, not hypothesised); more than one replica; multi-zone; the cluster
autoscaler with DRA; MIG, time-slicing, MPS.

## Found at zero cost (to complete in section 0)

- F1, versions: GKE DRA needs Standard >= 1.35 (docs, 2026-10 copy);
  DeviceTaintRule `v1` needs 1.37, so RAPID. The module defaults to REGULAR.
- F2, chart: GKE's page installs `nvidia/nvidia-dra-driver-gpu` 25.8.0 from
  NGC (helm.ngc.nvidia.com). The project lives in
  `kubernetes-sigs/dra-driver-nvidia-gpu`; latest tag **v25.12.0** (commit
  `0882da87`), chart `deployments/helm/nvidia-dra-driver-gpu` 25.12.0, image
  `nvcr.io/nvidia/k8s-dra-driver-gpu` (digest read in the drill), gate
  `NVMLDeviceHealthCheck` in `featureGates`. Full GPUs carry a `uuid`
  attribute (`cmd/gpu-kubelet-plugin/partitions.go`): the remediator's
  match key exists.
- F3, injection and the metric name, read in dcgm-exporter 4.9.0 (commit
  `4e663a52`): its own host tests inject with `dcgmi test --inject --gpuid
  N -f 230 -v <xid>` against a separate host engine and expect
  "Successfully injected"; the exporter publishes field 230 as
  **`DCGM_FI_DEV_XID_ERROR`** (singular, `etc/default-counters.csv`), not
  the field's name `DCGM_FI_DEV_XID_ERRORS`. The remediator reads both
  (unit test). The COS driver installer at
  `GoogleCloudPlatform/container-engine-accelerators@1dac9a19`
  (`nvidia-driver-installer/cos/daemonset-preloaded-latest.yaml`, `--version=latest`)
  targets GPU nodes without `cloud.google.com/gke-gpu-driver-version`.
- F4, the 110 s drain: a pod evicted by a device taint drains through the
  preStop meant for rollouts and spot reclaims (kind finding). With an
  injected Xid the GPU still works, so the old pod keeps answering during
  the drain; with a dead GPU it would not. Measured here, not changed.

## Hypotheses, pre-registered

Thresholds are constants in the session script (section 0), written before
the session; they do not move after it.

| ID | Hypothesis | Holds if | Refuted if |
|---|---|---|---|
| H0 | The GPU stack comes up without the GKE-managed driver | both GPU nodes Ready; driver >= 580.65.06 in `nvidia-smi` from the installer; `kubectl get resourceslices` shows 2 devices, driver `gpu.nvidia.com`, one per node; no `nvidia.com/gpu` in node allocatable | anything missing 30 min after the GPU nodes are Ready: teardown |
| H1 | The model serves from a DRA claim on a real GPU | VllmService Ready, its pod's claim allocated a `gpu.nvidia.com` device, `nvidia-smi` in the pod shows exactly 1 GPU (the allocated UUID), first request after Ready 200 | not Ready 20 min after H0, after 10 min of diagnosis: teardown |
| H2 | The fault is seen in telemetry | after the Xid 79 injection on the serving GPU, the exporter's `DCGM_FI_DEV_XID_ERROR` for that GPU reads 79 within 30 s | not within 30 s |
| H3 | The platform acts on it by itself | the remediator writes the `NoExecute` DeviceTaintRule for that GPU's device within 30 s of H2's reading, and the pod's eviction is requested within 60 s of the injection, with no human command | no rule, a rule on another device, or no eviction within 60 s |
| H4 | Recovery on the healthy GPU | the replacement is allocated the other node's GPU, never the faulty one, and the service is Ready and answers 200 within 600 s of the injection | not within 600 s, or allocated the faulty GPU |
| H5 | The outage is what the design says | probe failures happen only between the old pod leaving the endpoints and the replacement Ready; total failed seconds reported against a 99.0 % 1-hour error budget (36 s) | failures outside that window (the outage is then not explained) |
| H6 | No healthy GPU is reported, not hidden | with the second GPU injected too, within 60 s of the replacement's eviction the VllmService reads `Ready=False` with "pods unschedulable: ..." | not within 60 s |
| H7 | Repair | after the operator (human) deletes both rules and resets the injected fields, Ready and 200 within 600 s | not within 600 s |
| H8 | Teardown clean, cost under cap | targeted destroy deletes exactly what the plan lists; then 0 clusters, 0 instances, 0 disks; real cost read the next day below the B-012 cap | anything left, or cost above cap |

Limits, said up front: one sample, one replica, one zone, an injected
fault (DCGM), not a real one; H5's budget is a yardstick for one hour, not
an SLO of the service.

## Clock and stops

- **T0** = approval of the `terraform apply` job. Billing starts there.
- Reminders (the thread sets them at T0): **T0+1h15** check, **T0+1h30**
  start teardown whatever the state, **T0+1h45** forced: teardown running.
  Hard limit 2 h.
- GPU nodes not Ready within **30 min** of the apply (stockout in the zone):
  teardown (no zone hopping inside the session).
- H0 or H1 refuted after its diagnosis time: teardown.
- Never cancel a running `terraform apply`.

## 0. Zero-cost preparation (one PR here, one in platform-notes)

1. Module: `release_channel` RAPID for this session's tag; a DRA GPU pool
   variant (fixed 2 nodes, one zone, on-demand, driver disabled, the two
   labels); `ci/validate.sh` checks the variant renders and that the
   default pool is unchanged.
2. `platform/gpu-dra/`: driver installer (commit pin), NVIDIA DRA driver
   values, `nv-hostengine` + `dcgm-exporter` (digests), Alloy scrape of the
   exporter; rendered and kubeconform-checked in CI.
3. `gpu-fault-remediator`: script + RBAC (DeviceTaintRule create, Events
   create, ResourceSlices get/list); **proven on kind first** with the DRA
   example driver and a fake exporter endpoint that serves an Xid 79 line:
   same H3 timing, cost 0.
4. The session script with H0-H7 thresholds as constants and one JSON
   result line, as `dra-check.sh` in the operator.
5. Drill: images pulled by digest on a runner without a GPU; F3 checked on
   the DCGM image (`dcgmi test --help` lists `--inject`).
6. Preflight lines as A-032 (prices of the day, L4 quota, RAPID versions,
   nothing running, authorized network), then this runbook's sections 1-8
   with the commands filled in.

## 1-8. Commands

Written in section 0's PR, following A-032's sections (apply from CI,
platform from Git, GPU stack, H0-H7 in one background job with a log, the
two injections and the repair, collect, targeted destroy, after).
