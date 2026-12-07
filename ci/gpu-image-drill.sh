#!/usr/bin/env bash
# Zero-cost drill of the vLLM GPU image before a paid L4 session (runbook
# docs/runbooks/live-a032.md, section 0). Runs INSIDE the image, on a runner
# with no GPU, and checks what can be checked without one:
#   D1 CUDA runtime of the image, and the driver floor it implies.
#   D2 vLLM's compiled extensions load with the LD_LIBRARY_PATH the operator
#      sets on GPU pods (/usr/local/nvidia/lib64 only); the only misses allowed
#      are the driver's own libraries, which GKE mounts there on a GPU node.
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

SITE=$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')

echo "== D2 extensions load with the LD_LIBRARY_PATH the operator sets"
# ldd alone cannot answer this: vLLM's extensions need libtorch/libc10, which
# the dynamic loader finds only after Python has imported torch. So each
# extension is imported the way vLLM imports it, after torch, under the
# operator's LD_LIBRARY_PATH and, as control, under the image's own. The only
# failures allowed are the driver's libraries (libcuda, libnvidia-*), which
# GKE mounts under /usr/local/nvidia/lib64 on a GPU node and are absent here.
cat > /tmp/load.py <<'PY'
import glob, importlib.util, os, re, sys, sysconfig
import torch  # noqa: F401 (vLLM imports torch first; its libraries load here)
site = sysconfig.get_paths()["purelib"]
bad, driver, ok = [], [], 0
for f in sorted(glob.glob(os.path.join(site, "vllm", "**", "*.so"), recursive=True)):
    mod = os.path.relpath(f, site)[:-3].split(".")[0].replace(os.sep, ".")
    try:
        # The extension file itself, not its package: a package __init__ can
        # replace the loader's error with its own message (vllm_flash_attn).
        spec = importlib.util.spec_from_file_location(mod, f)
        spec.loader.exec_module(importlib.util.module_from_spec(spec))
        ok += 1
    except Exception as e:  # ImportError, OSError, or an init error
        msg = str(e).splitlines()[0][:200]
        (driver if re.search(r"libcuda\.so|libnvidia-", msg) else bad).append(f"{mod}: {msg}")
print(f"loaded {ok}, driver-only misses {len(driver)}, other failures {len(bad)}")
for line in driver[:5]:
    print("  driver:", line)
for line in bad:
    print("  OTHER:", line)
sys.exit(1 if bad else 0)
PY
echo "[operator] LD_LIBRARY_PATH=/usr/local/nvidia/lib64"
LD_LIBRARY_PATH=/usr/local/nvidia/lib64 python3 /tmp/load.py && ok "D2 extensions load under the operator's LD_LIBRARY_PATH (only driver libraries missing)" || bad "D2 an extension fails to load under the operator's LD_LIBRARY_PATH"
echo "[control] image LD_LIBRARY_PATH=$LD_LIBRARY_PATH"
python3 /tmp/load.py >/dev/null 2>&1 && echo "INFO D2 control arm: loads" || echo "INFO D2 control arm: fails too (same image, not the override)"
python3 - <<'PY' && ok "D2 python imports (torch, vllm) without a GPU" || bad "D2 python imports"
import torch, vllm
print("torch", torch.__version__, "cuda", torch.version.cuda, "vllm", vllm.__version__)
PY

echo "== D3 flags"
# `vllm serve --help` builds the engine config, which infers the device and
# fails with no GPU ("Failed to infer device type", seen in this drill). vLLM
# derives each serve flag from a config dataclass field (--enforce-eager from
# enforce_eager), so the check reads the field declarations instead.
for f in --host --port --served-model-name --enforce-eager --shutdown-timeout --revision; do
  field=$(tr - _ <<<"${f#--}")
  hit=$(grep -rlE "^    ${field}: " "$SITE/vllm/engine/arg_utils.py" "$SITE/vllm/entrypoints" "$SITE/vllm/config" 2>/dev/null | head -1)
  [ -n "$hit" ] && ok "D3 vllm serve $f (field ${field} in ${hit#$SITE/})" || bad "D3 vllm serve: no field ${field} for $f"
done
BENCH_HELP=$(vllm bench serve --help=all 2>&1); rc=$?
echo "vllm bench serve --help=all: exit $rc, $(wc -l <<<"$BENCH_HELP") lines"; head -5 <<<"$BENCH_HELP"; [ "$rc" = 0 ] || tail -15 <<<"$BENCH_HELP"
for f in --base-url --model --tokenizer --dataset-name --random-input-len --random-output-len --num-prompts \
         --request-rate --max-concurrency --seed --percentile-metrics --metric-percentiles --ignore-eos \
         --save-result --result-dir --result-filename; do
  grep -qE -- "(^|[ ,])$f([ =,]|$)" <<<"$BENCH_HELP" && ok "D3 vllm bench serve $f" || bad "D3 vllm bench serve has no $f"
done

echo "== D4 result keys read by ci/ladder-summary.py"
SRC=$(grep -rl --include='*.py' 'output_throughput' "$SITE/vllm/benchmarks" 2>/dev/null | head -5)
echo "benchmark sources: $SRC"
for k in '"completed"' '"failed"' '"duration"' '"total_output_tokens"' '"output_throughput"' '"request_rate"' '_ttft_ms' '_tpot_ms'; do
  if [ -n "$SRC" ] && grep -q -- "$k" $SRC; then ok "D4 key $k"; else bad "D4 key $k not found in vllm/benchmarks"; fi
done

echo; if [ "$fail" = 0 ]; then echo "RESULT: drill passed"; else echo "RESULT: drill failed"; fi
exit "$fail"
