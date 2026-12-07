#!/usr/bin/env bash
# Zero-cost drill of the vLLM GPU image before a paid L4 session (runbook
# docs/runbooks/live-a032.md, section 0). Runs INSIDE the image, on a runner
# with no GPU, and checks what can be checked without one:
#   D1 CUDA runtime of the image, and the driver floor it implies.
#   D2 shared libraries resolve with the LD_LIBRARY_PATH the operator sets on
#      GPU pods (/usr/local/nvidia/lib64 only); the only misses allowed are the
#      driver's own libraries, which GKE mounts there on a GPU node.
#   D3 every flag the operator renders for the fleet, and every flag the
#      runbook passes to `vllm bench serve`, exists in this vLLM.
#   D4 the result keys ci/ladder-summary.py reads are written by this vLLM's
#      benchmark code.
# Usage: docker run --rm --entrypoint bash -v "$PWD/ci:/ci:ro" IMAGE /ci/gpu-image-drill.sh
set -u
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== D1 CUDA runtime"
echo "CUDA_VERSION=${CUDA_VERSION:-unset} VLLM_ENABLE_CUDA_COMPATIBILITY=${VLLM_ENABLE_CUDA_COMPATIBILITY:-unset}"
case "${CUDA_VERSION:-}" in
  13.*) ok "D1 CUDA ${CUDA_VERSION}: needs NVIDIA driver >= 580.65.06 (GKE gpu_driver_version LATEST)";;
  12.*) ok "D1 CUDA ${CUDA_VERSION}: R535 or newer is enough";;
  *)    bad "D1 unknown CUDA_VERSION '${CUDA_VERSION:-}'";;
esac

echo "== D2 shared libraries with the operator's LD_LIBRARY_PATH"
SITE=$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')
DRIVER_LIBS='^(libcuda\.so\.1|libcuda\.so|libnvidia-ml\.so\.1|libnvidia-ptxjitcompiler\.so\.1|libnvidia-nvvm\.so\.4)$'
check_ld() { # label LD_LIBRARY_PATH -> prints libraries not found outside the driver set
  local miss
  miss=$(find "$SITE/vllm" "$SITE/torch/lib" -name '*.so*' -type f 2>/dev/null \
    | while read -r f; do LD_LIBRARY_PATH="$2" ldd "$f" 2>/dev/null | awk -v f="$f" '/not found/{print $1"\t"f}'; done \
    | sort -u)
  local other
  other=$(printf '%s\n' "$miss" | awk -F'\t' 'NF' | cut -f1 | sort -u | grep -Ev "$DRIVER_LIBS" || true)
  echo "[$1] missing (all): $(printf '%s\n' "$miss" | awk -F'\t' 'NF' | cut -f1 | sort -u | paste -sd' ')"
  if [ -n "$other" ]; then
    echo "[$1] missing outside the driver set:"; printf '%s\n' "$miss" | grep -E "^($(echo "$other" | paste -sd'|'))"$'\t' | head -20
    return 1
  fi
}
check_ld operator /usr/local/nvidia/lib64 && ok "D2 operator LD_LIBRARY_PATH: only driver libraries missing" || bad "D2 operator LD_LIBRARY_PATH drops a library the image needs"
# Control arm: the image's own LD_LIBRARY_PATH, to show what the override changes.
check_ld image "$LD_LIBRARY_PATH" && ok "D2 control (image LD_LIBRARY_PATH)" || echo "INFO D2 control arm also misses libraries (see above)"
python3 - <<'PY' && ok "D2 python imports (torch, vllm) without a GPU" || bad "D2 python imports"
import torch, vllm
print("torch", torch.__version__, "cuda", torch.version.cuda, "vllm", vllm.__version__)
PY

echo "== D3 flags"
SERVE_HELP=$(vllm serve --help=all 2>/dev/null)
[ -n "$SERVE_HELP" ] || { SERVE_HELP=$(vllm serve --help 2>&1); }
for f in --host --port --served-model-name --enforce-eager --shutdown-timeout --revision; do
  grep -q -- "$f\b" <<<"$SERVE_HELP" && ok "D3 vllm serve $f" || bad "D3 vllm serve has no $f"
done
BENCH_HELP=$(vllm bench serve --help 2>&1)
for f in --base-url --model --tokenizer --dataset-name --random-input-len --random-output-len --num-prompts \
         --request-rate --max-concurrency --seed --percentile-metrics --metric-percentiles --ignore-eos \
         --save-result --result-dir --result-filename; do
  grep -q -- "$f\b" <<<"$BENCH_HELP" && ok "D3 vllm bench serve $f" || bad "D3 vllm bench serve has no $f"
done

echo "== D4 result keys read by ci/ladder-summary.py"
SRC=$(grep -rl --include='*.py' 'output_throughput' "$SITE/vllm/benchmarks" 2>/dev/null | head -5)
echo "benchmark sources: $SRC"
for k in '"completed"' '"failed"' '"duration"' '"total_output_tokens"' '"output_throughput"' '"request_rate"' '_ttft_ms' '_tpot_ms'; do
  if [ -n "$SRC" ] && grep -q -- "$k" $SRC; then ok "D4 key $k"; else bad "D4 key $k not found in vllm/benchmarks"; fi
done

echo; if [ "$fail" = 0 ]; then echo "RESULT: drill passed"; else echo "RESULT: drill failed"; fi
exit "$fail"
