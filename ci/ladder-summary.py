#!/usr/bin/env python3
"""Verdicts of live A-032 (docs/runbooks/live-a032.md) from `vllm bench serve`
result files. Thresholds are the pre-registered ones of the runbook; they are
constants here so that nobody tunes them after reading the numbers.

  python3 ci/ladder-summary.py DIR --gpu-eur-h X --cluster-eur-h Y
  python3 ci/ladder-summary.py --self-test

DIR holds first.json (H4), c0.json (H4, H5) and r<rate>.json for the ladder
(H6, H7). A missing key stops the run: a silent default would turn a
renamed field into a passing verdict.
"""
import glob, json, os, re, sys, tempfile

TTFT_P95_SLO_MS = 1000.0   # team-demo objective: TTFT p95 <= 1.0 s
TPOT_P95_SLO_MS = 100.0    # D-0142: TPOT within 100 ms at the 95th percentile
FIRST_VS_C0 = 2.0          # H4: first request TTFT <= 2x C0 median TTFT
V0110_TPOT_MEAN_MS = 61.9  # B-010, vLLM v0.11.0, same model, same L4 shape, eager
H5_TOLERANCE = 1.10        # H5: v0.34.0 C0 TPOT mean <= +10 %
H6_HOLDS_AT = 2.0          # H6 prediction: SLO holds at 2 req/s ...
H6_BREAKS_BY = 8.0         # ... and is broken by 8 req/s
H7_EUR_PER_M_MAX = 1.5     # H7 prediction: GPU node EUR per 1M output tokens at the knee


def need(d, k, f):
    if k not in d:
        sys.exit(f"{f}: key {k!r} missing; keys are {sorted(d)}")
    return d[k]


def load(path):
    with open(path) as fh:
        d = json.load(fh)
    failed = d["failed"] if "failed" in d else need(d, "num_prompts", path) - need(d, "completed", path)
    return {
        "completed": need(d, "completed", path),
        "failed": failed,
        "duration": need(d, "duration", path),
        "out_tok_s": need(d, "output_throughput", path),
        "ttft_med": need(d, "median_ttft_ms", path),
        "ttft_p95": need(d, "p95_ttft_ms", path),
        "tpot_mean": need(d, "mean_tpot_ms", path),
        "tpot_p95": need(d, "p95_tpot_ms", path),
    }


def summarize(dirpath, gpu_eur_h, cluster_eur_h):
    out, verdicts = [], {}
    c0 = load(os.path.join(dirpath, "c0.json"))
    fp = os.path.join(dirpath, "first.json")
    if os.path.exists(fp):
        first = load(fp)
        h4 = first["ttft_p95"] <= FIRST_VS_C0 * c0["ttft_med"]
        verdicts["H4"] = (h4, f"first request TTFT {first['ttft_p95']:.0f} ms vs C0 median {c0['ttft_med']:.0f} ms (limit {FIRST_VS_C0}x)")
    else:
        # Not measured is its own verdict: never a pass (A-032, 2026-12-07).
        verdicts["H4"] = (None, "first request after Ready not measured (no first.json)")
    h5 = c0["tpot_mean"] <= V0110_TPOT_MEAN_MS * H5_TOLERANCE
    verdicts["H5"] = (h5, f"C0 TPOT mean {c0['tpot_mean']:.1f} ms vs v0.11.0 {V0110_TPOT_MEAN_MS} ms (limit +{(H5_TOLERANCE - 1) * 100:.0f} %)")

    rows = []
    for f in glob.glob(os.path.join(dirpath, "r*.json")):
        m = re.fullmatch(r"r([0-9.]+)\.json", os.path.basename(f))
        if m:
            r = load(f)
            r["rate"] = float(m.group(1))
            r["slo"] = r["failed"] == 0 and r["ttft_p95"] <= TTFT_P95_SLO_MS and r["tpot_p95"] <= TPOT_P95_SLO_MS
            rows.append(r)
    if not rows:
        sys.exit(f"{dirpath}: no r<rate>.json")
    rows.sort(key=lambda r: r["rate"])
    out.append("| req/s | ok | failed | TTFT p50 ms | TTFT p95 ms | TPOT mean ms | TPOT p95 ms | out tok/s | SLO |")
    out.append("|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        out.append(f"| {r['rate']:g} | {r['completed']} | {r['failed']} | {r['ttft_med']:.0f} | {r['ttft_p95']:.0f} | "
                   f"{r['tpot_mean']:.1f} | {r['tpot_p95']:.1f} | {r['out_tok_s']:.0f} | {'met' if r['slo'] else 'MISSED'} |")
    met = [r for r in rows if r["slo"]]
    knee = max(met, key=lambda r: r["rate"]) if met else None
    holds = any(r["slo"] for r in rows if r["rate"] == H6_HOLDS_AT)
    broken = any(not r["slo"] for r in rows if r["rate"] <= H6_BREAKS_BY)
    verdicts["H6"] = (holds and broken, f"knee {knee['rate']:g} req/s" if knee else "SLO missed at every rate")
    if knee:
        m_tok_h = knee["out_tok_s"] * 3600 / 1e6
        gpu = gpu_eur_h / m_tok_h
        whole = (gpu_eur_h + cluster_eur_h) / m_tok_h
        verdicts["H7"] = (gpu <= H7_EUR_PER_M_MAX, f"{gpu:.2f} EUR per 1M output tokens (GPU node), {whole:.2f} with the whole cluster, at {knee['rate']:g} req/s")
    else:
        verdicts["H7"] = (False, "no knee: no rate met the SLO")
    out.append("")
    for k, (v, why) in verdicts.items():
        out.append(f"{k} {'NOT MEASURED' if v is None else 'HOLDS' if v else 'REFUTED'}: {why}")
    return "\n".join(out), verdicts


def self_test():
    def res(rate, ttft95, tpot95, failed=0):
        return {"completed": 100 - failed, "failed": failed, "duration": 60, "output_throughput": 100 * rate,
                "median_ttft_ms": ttft95 / 2, "p95_ttft_ms": ttft95, "mean_tpot_ms": tpot95 * 0.8, "p95_tpot_ms": tpot95}
    with tempfile.TemporaryDirectory() as d:
        files = {"first.json": res(1, 90, 60), "c0.json": res(1, 100, 60), "r1.json": res(1, 300, 70),
                 "r2.json": res(2, 600, 90), "r4.json": res(4, 1500, 120), "r8.json": res(8, 5000, 200, failed=3)}
        for n, c in files.items():
            json.dump(c, open(os.path.join(d, n), "w"))
        text, v = summarize(d, 0.6, 0.2)
        print(text)
        assert v["H4"][0] and v["H5"][0] and v["H6"][0] and "knee 2" in v["H6"][1], v
        # 2 req/s * 100 tok/s/req = 200 tok/s = 0.72 M/h -> 0.6/0.72 = 0.83 EUR/M
        assert v["H7"][0] and "0.83" in v["H7"][1], v
        json.dump(res(1, 150, 60), open(os.path.join(d, "first.json"), "w"))
        _, v = summarize(d, 0.6, 0.2)
        assert not v["H4"][0], v
        json.dump(res(2, 1200, 90), open(os.path.join(d, "r2.json"), "w"))
        _, v = summarize(d, 0.6, 0.2)
        assert not v["H6"][0] and "knee 1" in v["H6"][1], v
        os.remove(os.path.join(d, "first.json"))
        _, v = summarize(d, 0.6, 0.2)
        assert v["H4"][0] is None, v
        bad = res(1, 100, 60); del bad["p95_tpot_ms"]
        json.dump(bad, open(os.path.join(d, "c0.json"), "w"))
        try:
            summarize(d, 0.6, 0.2)
        except SystemExit as e:
            assert "p95_tpot_ms" in str(e)
        else:
            raise AssertionError("a missing key must stop the run")
    print("self-test passed")


if __name__ == "__main__":
    a = sys.argv[1:]
    if a == ["--self-test"]:
        self_test()
    elif len(a) == 5 and a[1] == "--gpu-eur-h" and a[3] == "--cluster-eur-h":
        text, _ = summarize(a[0], float(a[2]), float(a[4]))
        print(text)
    else:
        sys.exit(__doc__)
