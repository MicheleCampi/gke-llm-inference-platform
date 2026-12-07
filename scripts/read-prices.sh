#!/usr/bin/env bash
# Prices of what a GPU session runs, read from the Cloud Billing Catalog API
# on the day (BUDGET rule 2), in EUR: L4 GPU and G2 core/RAM (gpu-pool,
# g2-standard-4), E2 core/RAM (system-pool, e2-standard-2), the regional
# cluster fee, and pd-balanced. Read-only; needs gcloud logged in.
# Usage: scripts/read-prices.sh [region]   (default us-central1)
set -euo pipefail
R=${1:-us-central1}
TOKEN=$(gcloud auth print-access-token)
python3 - "$R" "$TOKEN" <<'PY'
import json, sys, urllib.parse, urllib.request
region, token = sys.argv[1], sys.argv[2]
services = {"Compute Engine": "6F81-5844-456A", "Kubernetes Engine": "CCD8-9BF1-090E"}
want = [
    ("Compute Engine", lambda d: "L4" in d and "GPU" in d),
    ("Compute Engine", lambda d: d.startswith("G2 Instance Core running in")),
    ("Compute Engine", lambda d: d.startswith("G2 Instance Ram running in")),
    ("Compute Engine", lambda d: d.startswith("E2 Instance Core running in")),
    ("Compute Engine", lambda d: d.startswith("E2 Instance Ram running in")),
    ("Compute Engine", lambda d: d.startswith("Balanced PD Capacity")),
    ("Kubernetes Engine", lambda d: "Regional Kubernetes Clusters" in d or "Regional Kubernetes Cluster" in d),
]
for name, sid in services.items():
    tok, n = "", 0
    while True:
        q = urllib.parse.urlencode({"currencyCode": "EUR", "pageSize": 5000, "pageToken": tok})
        req = urllib.request.Request(f"https://cloudbilling.googleapis.com/v1/services/{sid}/skus?{q}",
                                     headers={"Authorization": f"Bearer {token}"})
        page = json.load(urllib.request.urlopen(req, timeout=60))
        for s in page.get("skus", []):
            d, regs = s["description"], s.get("serviceRegions", [])
            if region not in regs and "global" not in regs:
                continue
            if not any(svc == name and f(d) for svc, f in want):
                continue
            # On-demand, Spot/Preemptible and flex-start (DWS) all print, with
            # their usage type; commitments do not apply to a 2 h session.
            if str(s["category"].get("usageType", "")).startswith("Commit"):
                continue
            for p in s.get("pricingInfo", [])[:1]:
                e = p["pricingExpression"]
                for t in e["tieredRates"]:
                    u = t["unitPrice"]
                    v = int(u.get("units") or 0) + u.get("nanos", 0) / 1e9
                    print(f"{v:.6f} EUR/{e['usageUnit']}\t{d}\t{s['category'].get('usageType')}\tfrom {t.get('startUsageAmount', 0)}\t{s['skuId']}")
            n += 1
        tok = page.get("nextPageToken", "")
        if not tok:
            break
    print(f"# {name}: {n} SKUs matched in {region}", file=sys.stderr)
PY
