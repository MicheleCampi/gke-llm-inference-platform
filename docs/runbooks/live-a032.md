# Live A-032: current vLLM on a real L4 (ROADMAP G)

One short paid session on this repository's GKE cluster, one L4 in
us-central1, to answer one question with a measurement of our own: **do the
current pins (vLLM v0.34.0 by digest, vllm-coldstart-operator 0.23.0 from its
signed OCI chart) serve on a real GPU, and at what latency, capacity and cost?**
The only L4 runs so far (2026-06-14, B-009 on 2026-11-09, B-010 on
2026-11-11) served vLLM v0.11.0.

Budget line: platform-notes `registro/BUDGET.md`, GCP section, row **B-011**
(A-032 in the ROADMAP). Nothing here runs until Michele approves that row's
cap. Every command runs from optim-dev, one line at a time, in
`~/gke-llm-inference-platform` at tag **v0.9.1**; raw outputs go to `~/a032/`.

## Scope

In: platform from Git at v0.9.1; the bridge-rendered FleetService
`team-demo/qwen-7b-fleet` (Qwen2.5-7B-Instruct, revision `a09a354`, bf16, one
L4, `--enforce-eager` because a FleetService template has no warmupStrategy
and the default is Eager); scale-up of the GPU pool from zero by the operator
(`provisionOnEmpty`, never run live: B-010 used a hand-made placeholder Pod);
latency, capacity at the SLO, EUR per million output tokens.

Out, said in the evidence: **signed weights** (the operator verifies a
signature only for `s3://` models, ADR-0033; on GKE the weights come from the
Hugging Face Hub pinned by revision; signed weights stay proven on EKS,
A-031); **platform charts** (argo-cd 9.5.21, external-secrets 2.6.0, alloy
1.10.0 run as pinned: Renovate has not opened a PR on this repository yet, so
they are behind the EKS twin; this session does not claim them current);
tensor parallelism, more than one GPU, CUDA graphs, quantization.

## Found at zero cost before the session

- **F0, driver.** vLLM images are CUDA 13.0 only from v0.33.0
  (`CUDA_VERSION=13.0.2` in the v0.34.0 image config, read 2026-12-07) and
  need an NVIDIA driver >= 580.65.06; the image sets
  `VLLM_ENABLE_CUDA_COMPATIBILITY=0`. GKE's `DEFAULT` driver for NVIDIA_L4 on
  Container-Optimized OS is the R535 branch (535.288.01 in the COS GPU driver
  table read the same day), `LATEST` is 580.126.09. With the module's
  `DEFAULT`, the session would have paid for a GPU node on which the engine
  cannot start. Fixed before spending: `gpu_driver_version` defaults to
  `LATEST`, and `ci/validate.sh` fails if it moves (with a negative case).
- **Drill** (`.github/workflows/gpu-image-drill.yml`, `ci/gpu-image-drill.sh`):
  the image pulled by digest on a runner with no GPU; shared libraries under
  the operator's `LD_LIBRARY_PATH=/usr/local/nvidia/lib64`, the flags the
  operator renders and the runbook passes to `vllm bench serve`, the result
  keys `ci/ladder-summary.py` reads. It must be green on the PR that tags
  v0.9.1.

## Hypotheses, pre-registered

Thresholds are constants in `ci/ladder-summary.py` (H4-H7), written before
the session; they do not move after it.

| ID | Hypothesis | Holds if | Refuted if |
|---|---|---|---|
| H0 | The GPU node runs the R580 driver the CUDA 13 image needs | `nvidia-smi` in the vLLM container shows driver >= 580.65.06 and CUDA 13.x | driver < 580.65.06, or vLLM fails on a CUDA driver error: stop, teardown |
| H1 | The platform comes up from Git at v0.9.1 | every Argo CD Application Synced and Healthy within 30 min of `root`, including `monitoring` (README Limits: `ignoreDifferences` never applied live); operator Pod image `@sha256:` from chart 0.23.0; no GMP collector Pods (`gmp-system` empty) | any Application not Healthy at 30 min and no cause found in 15 |
| H2 | The operator scales the GPU pool from zero by itself | a `*-provision` placeholder Pod appears for `qwen-7b-fleet`, a `gpu-pool` node becomes Ready with no Pod created by hand | no placeholder, or no scale-up event within 10 min of the FleetService |
| H3 | vLLM v0.34.0 serves on the L4 under operator 0.23.0 | fleet `readyReplicas=1` within 30 min of the GPU node Ready, 0 restarts | not Ready at 30 min: 10 min of diagnosis, then teardown |
| H4 | Ready means warm on GPU | TTFT of the first request after Ready <= 2x the C0 median TTFT | > 2x |
| H5 | No decode regression against v0.11.0 | C0 TPOT mean <= 68.1 ms (B-010: 61.9 ms, +10 %) | > 68.1 ms |
| H6 | Capacity at the SLO, 512 in / 128 out | SLO (TTFT p95 <= 1.0 s, TPOT p95 <= 100 ms, 0 failed) met at 2 req/s and missed at some rate <= 8 req/s; knee = highest rate that meets it | missed at 2 req/s, or met at 8 req/s (then the ladder did not find the knee: said, not extended) |
| H7 | Cost at the knee | <= 1.5 EUR per million output tokens, GPU node price (L4 + G2 core and RAM) from section 0 | > 1.5 |
| H8 | Teardown clean | targeted destroy deletes exactly 8; then 0 clusters, 0 instances, 0 disks in the project | anything left |

Limits, said up front: one sample, one GPU, one model, eager mode; the
benchmark client runs inside the vLLM Pod (3 vCPU shared with the server);
H5 compares with B-010, whose prompts were not the same (B-010: ~40 in,
~32 out, 21 sequential requests; C0 here: 40 in, 32 out, 21 sequential).

## Clock and stops

- **T0** = approval of the `terraform apply` job (section 1). Billing starts there.
- Reminders (the thread sets them at T0): **T0+1h30** check, **T0+1h45**
  start teardown whatever the state (limit - 15 min), **T0+2h00** forced:
  teardown must be running.
- GPU node not Ready within **60 min** of `root` (flex-start queue, stockout
  in a, b and c): teardown.
- H0 refuted, or H3 refuted after 10 min of diagnosis: teardown.
- Real spend reaching the cap in billing: teardown (billing lags; the clock
  is the operative stop).
- Backstop outside us: `max_run_duration` stops the GPU node 4 h after it
  starts.
- Never cancel a running `terraform apply`.

## 0. Preflight (cost 0, any day before)

    cd ~/gke-llm-inference-platform && git fetch -q --tags origin && git checkout -q main && git pull -q && scripts/promote-tag.sh --check v0.9.1 && mkdir -p ~/a032

    gcloud config get-value project

Prices of the day (BUDGET rule 2); paste the output in the thread, the
BUDGET row is updated before the apply if a price moved:

    bash scripts/read-prices.sh us-central1 | tee ~/a032/prices.txt

GKE version the cluster will get (REGULAR channel default), and that it is
not in extended support:

    gcloud container get-server-config --region us-central1 --format="yaml(channels)" | grep -A3 "channel: REGULAR"

L4 quota in the region and in the project:

    gcloud compute regions describe us-central1 --format=json | python3 -c "import json,sys; [print(q['metric'], q['usage'], '/', q['limit']) for q in json.load(sys.stdin)['quotas'] if 'L4' in q['metric'] or q['metric'] in ('GPUS_ALL_REGIONS','CPUS')]"; gcloud compute project-info describe --format=json | python3 -c "import json,sys; [print(q['metric'], q['usage'], '/', q['limit']) for q in json.load(sys.stdin)['quotas'] if q['metric']=='GPUS_ALL_REGIONS']"

Nothing is running, and the Grafana secret exists:

    gcloud container clusters list && gcloud compute instances list && gcloud compute disks list && gcloud secrets versions list grafana-cloud-remote-write --limit 1

optim-dev's public address must be the CIDR in the `AUTHORIZED_NETWORKS`
repository secret, or `kubectl` cannot reach the control plane:

    curl -4 -s https://ifconfig.me; echo

Drill green: the `gpu-image-drill` check on the PR that prepared v0.9.1.

## 1. Apply (T0)

    gh api -X POST repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/dispatches -f ref=main && sleep 8 && gh api "repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/runs?per_page=1" --jq '.workflow_runs[0] | "\(.id) \(.status) \(.created_at)"'

Approve the **plan** job (environment `terraform-plan`):

    R=$(gh api "repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/runs?per_page=1" --jq '.workflow_runs[0].id'); E=$(gh api repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R/pending_deployments --jq '.[0].environment.id'); gh api -X POST repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R/pending_deployments -F "environment_ids[]=$E" -f state=approved -f comment="A-032 plan" --jq '.[0].environment'

Read the plan; expected `Plan: 8 to add, 0 to change, 0 to destroy` (the 8
the targeted destroy removes). Anything else: stop and read it.

    R=$(gh api "repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/runs?per_page=1" --jq '.workflow_runs[0].id'); until J=$(gh api repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R/jobs --jq '.jobs[] | select(.name|startswith("terraform plan")) | select(.status=="completed") | .id') && [ -n "$J" ]; do echo "$(date -u +%T) plan running"; sleep 15; done; gh api repos/MicheleCampi/gke-llm-inference-platform/actions/jobs/$J/logs | grep -E "Plan:|No changes|gpu_driver_version|Error"

Approve the **apply** job (environment `terraform-apply`). **This is T0**:
tell the thread the time, it sets the reminders.

    R=$(gh api "repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/runs?per_page=1" --jq '.workflow_runs[0].id'); E=$(gh api repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R/pending_deployments --jq '.[0].environment.id'); gh api -X POST repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R/pending_deployments -F "environment_ids[]=$E" -f state=approved -f comment="A-032 apply" --jq '.[0].environment'; date -u +%T

Wait for it (about 18 min in B-009), one line every 20 s:

    R=$(gh api "repos/MicheleCampi/gke-llm-inference-platform/actions/workflows/apply.yml/runs?per_page=1" --jq '.workflow_runs[0].id'); until S=$(gh api repos/MicheleCampi/gke-llm-inference-platform/actions/runs/$R --jq '"\(.status) \(.conclusion)"') && [[ $S == completed* ]]; do echo "$(date -u +%T) $S"; sleep 20; done; echo "$(date -u +%T) $S"

## 2. Platform from Git (H1)

    gcloud container clusters get-credentials capstone-inference --region us-central1 --project rosy-precinct-477218-u8 && kubectl get nodes -o wide | tee ~/a032/nodes-system.txt

Argo CD, once (helm `--wait` is silent, so the line prints the Pods every 15 s):

    rm -f ~/a032/bootstrap.log; (scripts/bootstrap-argocd.sh > ~/a032/bootstrap.log 2>&1; echo "EXIT $?" >> ~/a032/bootstrap.log) & until grep -q '^EXIT' ~/a032/bootstrap.log 2>/dev/null; do echo "$(date -u +%T) $(kubectl -n argocd get pods --no-headers 2>/dev/null | awk '{print $3}' | sort | uniq -c | tr -s ' ' | tr '\n' ' ')"; sleep 15; done; tail -3 ~/a032/bootstrap.log

    scripts/promote-tag.sh v0.9.1; date -u +%T

Watch the Applications until all are Synced and Healthy; the line stops at
the H1 clock (30 min) whatever the state. Do not wait on it for the GPU: the
GPU watch of section 3 starts as soon as `team-demo` is Synced, in a second
terminal or right after this line (A-032 lost 35 min here, finding 2):

    D=$(( $(date +%s) + 1800 )); until kubectl -n argocd get applications --no-headers -o custom-columns=N:.metadata.name,S:.status.sync.status,H:.status.health.status | tee ~/a032/apps.txt | awk '$2!="Synced"||$3!="Healthy"{b=1} END{exit b}'; do [ "$(date +%s)" -gt "$D" ] && { echo "H1 CLOCK OVER: not all Synced/Healthy"; break; }; echo "$(date -u +%T) $(awk '$2!="Synced"||$3!="Healthy"{print $1":"$2"/"$3}' ~/a032/apps.txt | paste -sd' ')"; sleep 20; done; date -u +%T; cat ~/a032/apps.txt

H1 reads (operator image by digest, no GMP collectors, node service account):

    kubectl -n vllm-system get pods -o jsonpath='{range .items[*]}{.metadata.name} {.spec.containers[0].image}{"\n"}{end}' | tee ~/a032/h1-operator.txt; kubectl get pods -n gmp-system --no-headers 2>&1 | tee ~/a032/h1-gmp.txt; gcloud container node-pools describe system-pool --cluster capstone-inference --region us-central1 --format="value(config.serviceAccount)" | tee ~/a032/h1-node-sa.txt

## 3. GPU from zero (H2, H0, H3) and the first request (H4)

The team-demo Application delivers the FleetService; nobody creates a Pod by
hand. One background job, so an SSH drop stops nothing: it waits until the
fleet serves and sends the first request **immediately** after Ready (H4).
The H3 clock starts at the GPU node Ready time it logs.

    rm -f ~/a032/gpu.log; nohup bash -c 'until [ "$(kubectl -n team-demo get fleetservice qwen-7b-fleet -o jsonpath="{.status.readyReplicas}" 2>/dev/null)" = 1 ]; do echo "$(date -u +%T) fleet=$(kubectl -n team-demo get fleetservice qwen-7b-fleet -o jsonpath="{.status.phase}" 2>/dev/null) gpu-node=$(kubectl get nodes -l cloud.google.com/gke-nodepool=gpu-pool --no-headers 2>/dev/null | awk "{print \$1\":\"\$2}" | paste -sd,) pods=$(kubectl -n team-demo get pods --no-headers 2>/dev/null | awk "{print \$1\":\"\$3\":\"\$4}" | paste -sd" ")"; sleep 15; done; echo "$(date -u +%T) FLEET READY"; P=$(kubectl -n team-demo get pod -l inference.michelecampi.dev/fleet=qwen-7b-fleet -o name | head -1); kubectl -n team-demo exec $P -- vllm bench serve --base-url http://127.0.0.1:8000 --model Qwen/Qwen2.5-7B-Instruct --tokenizer Qwen/Qwen2.5-7B-Instruct --dataset-name random --random-input-len 40 --random-output-len 32 --ignore-eos --num-prompts 1 --max-concurrency 1 --seed 1 --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,95,99 --save-result --result-dir /tmp/a032 --result-filename first.json; echo "$(date -u +%T) FIRST-DONE"' > ~/a032/gpu.log 2>&1 & until grep -q FIRST-DONE ~/a032/gpu.log 2>/dev/null; do tail -1 ~/a032/gpu.log; sleep 20; done; grep -E "FLEET READY|TTFT|FIRST-DONE" ~/a032/gpu.log

If the SSH session drops: reconnect and `tail -5 ~/a032/gpu.log`.

H0 (driver and CUDA seen from the Pod, and the node's annotation):

    P=$(kubectl -n team-demo get pod -l inference.michelecampi.dev/fleet=qwen-7b-fleet -o name | head -1); kubectl -n team-demo exec $P -- nvidia-smi | tee ~/a032/h0-nvidia-smi.txt | head -12; kubectl get node -l cloud.google.com/gke-nodepool=gpu-pool -o yaml | grep -iE "cuda.driver-version.full|gke-gpu-driver-version:|topology.kubernetes.io/zone" | tee ~/a032/h0-node.txt

## 5. C0 and the ladder (H5, H6)

C0 (21 sequential requests, 40 in / 32 out, the B-010 shape), then the
ladder (512 in / 128 out, 200 requests per rate, Poisson arrivals, rates 1,
2, 4, 8), in one background job with a log; about 9 min (A-032: 14:10:51 to
14:19:52):

    P=$(kubectl -n team-demo get pod -l inference.michelecampi.dev/fleet=qwen-7b-fleet -o name | head -1); B="kubectl -n team-demo exec $P -- vllm bench serve --base-url http://127.0.0.1:8000 --model Qwen/Qwen2.5-7B-Instruct --tokenizer Qwen/Qwen2.5-7B-Instruct --dataset-name random --ignore-eos --percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,95,99 --save-result --result-dir /tmp/a032"; nohup bash -c "date -u +%T; $B --random-input-len 40 --random-output-len 32 --num-prompts 21 --max-concurrency 1 --seed 2 --result-filename c0.json; for r in 1 2 4 8; do date -u +%T; echo RATE \$r; $B --random-input-len 512 --random-output-len 128 --num-prompts 200 --request-rate \$r --seed 3 --result-filename r\$r.json; done; date -u +%T; echo BENCH-DONE" > ~/a032/bench.log 2>&1 & until grep -q BENCH-DONE ~/a032/bench.log 2>/dev/null; do echo "$(date -u +%T) $(grep -cE '^RATE' ~/a032/bench.log) rates started, $(grep -c 'Serving Benchmark Result' ~/a032/bench.log) runs done"; sleep 20; done; grep -E "RATE|Successful|Failed|Output token throughput|Median TTFT|P95 TTFT|Mean TPOT|P95 TPOT" ~/a032/bench.log

Copy the results out, then the verdicts (prices from section 0: GPU node =
L4 + 4 G2 cores + 16 GiB G2 RAM per hour; cluster = regional fee + 2 E2
cores + 8 GiB E2 RAM + 2 disks per hour):

    P=$(kubectl -n team-demo get pod -l inference.michelecampi.dev/fleet=qwen-7b-fleet -o name | head -1); kubectl -n team-demo cp ${P#pod/}:/tmp/a032 ~/a032/bench && ls -l ~/a032/bench

    python3 ci/ladder-summary.py ~/a032/bench --gpu-eur-h GPU_NODE_EUR_H --cluster-eur-h REST_EUR_H | tee ~/a032/verdicts.txt

(The thread computes the two hourly prices from `~/a032/prices.txt` and
gives this line with the numbers filled in.)

## 6. Collect (before the teardown)

    P=$(kubectl -n team-demo get pod -l inference.michelecampi.dev/fleet=qwen-7b-fleet -o name | head -1); kubectl -n team-demo logs $P > ~/a032/vllm.log; kubectl -n team-demo get events --sort-by=.lastTimestamp > ~/a032/events-team-demo.txt; kubectl get events -A --sort-by=.lastTimestamp > ~/a032/events-all.txt; kubectl -n team-demo get fleetservice,vllmservice,pods -o yaml > ~/a032/team-demo.yaml; kubectl -n vllm-system logs $(kubectl -n vllm-system get deploy -o name | head -1) --tail=2000 > ~/a032/operator.log 2>&1; kubectl get nodes -o wide > ~/a032/nodes.txt; kubectl -n team-demo describe $P > ~/a032/pod-describe.txt; grep -E "Loading weights took|Model loading took|KV cache|Maximum concurrency|torch.compile|startup complete|ERROR" ~/a032/vllm.log | head -30; tar czf ~/a032.tgz -C ~ a032 && ls -l ~/a032.tgz

## 7. Teardown (H8)

Targeted destroy from optim-dev (README, "stop the meter"); apply only a plan
that deletes exactly 8:

    cd ~/gke-llm-inference-platform/terraform && export TF_VAR_authorized_networks="[{cidr_block=\"$(curl -4 -s https://ifconfig.me)/32\",display_name=\"optim-dev\"}]" && terraform init -input=false -lockfile=readonly >/dev/null && terraform plan -destroy -target=module.gke_gpu -target=google_compute_subnetwork.subnet -target=google_compute_network.vpc -out=destroy.tfplan >/dev/null && terraform show -json destroy.tfplan | jq -r '[.resource_changes[] | select(.change.actions == ["delete"]) | .address] | length, .[]'

    rm -f ~/a032/destroy.log; (if test "$(terraform show -json destroy.tfplan | jq '[.resource_changes[] | select(.change.actions == ["delete"])] | length')" = 8; then terraform apply -no-color destroy.tfplan; echo "EXIT $?"; else echo "the plan does not delete exactly 8: NOT applied"; echo "EXIT 9"; fi) > ~/a032/destroy.log 2>&1 & until grep -q '^EXIT' ~/a032/destroy.log 2>/dev/null; do echo "$(date -u +%T) $(grep -c 'Destruction complete' ~/a032/destroy.log 2>/dev/null) destroyed"; sleep 20; done; tail -4 ~/a032/destroy.log

    cd ~/gke-llm-inference-platform && gcloud container clusters list && gcloud compute instances list && gcloud compute disks list && echo "TEARDOWN CHECKED $(date -u +%T)"

All three lists empty: **TEARDOWN CLEAN**. Then `rm terraform/destroy.tfplan`.

## 8. After

A-032 ran on 2026-12-07: [evidence](../evidence/live-a032-2026-12-07.md).
The fixes of its findings 2-4 are in the commands above.


- Real cost from the billing export the day after (finops/showback.sql),
  into the BUDGET row B-011.
- Evidence `docs/evidence/live-a032-<date>.md` (this repository): times, H0-H8
  verdicts with the raw lines, limits; README "Versions" and Limits updated
  with what was proven; DECISIONS in platform-notes.
