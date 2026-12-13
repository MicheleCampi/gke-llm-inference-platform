#!/usr/bin/env python3
"""gpu-fault-remediator: a fatal Xid seen by DCGM becomes a NoExecute device taint.

Every PERIOD seconds it reads the Prometheus text of every dcgm-exporter pod
(label selector EXPORTER_SELECTOR in EXPORTER_NAMESPACE, port EXPORTER_PORT).
A GPU whose last-Xid gauge (DCGM field 230, DCGM_FI_DEV_XID_ERRORS; dcgm-exporter
4.9.0 exports it as DCGM_FI_DEV_XID_ERROR, etc/default-counters.csv) is a fatal Xid (FATAL_XIDS) is
matched by UUID to the device that advertises it in a ResourceSlice, and a
DeviceTaintRule (resource.k8s.io/v1) with effect NoExecute is created for that
device: the pods that hold it are evicted, the scheduler gives their
replacements another device. The rule is never deleted here: a human repairs
(deletes the rule) once the GPU is known good.

Standard library only; talks to the API server with the pod's service account.
One JSON line per action on stdout.
"""
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request

RULE_PREFIX = "xid-"
TAINT_KEY = "remediator.michelecampi.dev/xid"
MANAGED_BY = "gpu-fault-remediator"
# Xids that mean the GPU cannot be trusted with work until it is reset or
# replaced (NVIDIA Xid catalogue): 48 DBE ECC, 63/64 row remapping, 74 NVLink,
# 79 fallen off the bus, 92 high single-bit ECC rate, 94/95 contained and
# uncontained ECC, 119/120 GSP errors.
DEFAULT_FATAL = "48,63,64,74,79,92,94,95,119,120"

METRIC = re.compile(r'^DCGM_FI_DEV_XID_ERRORS?\{(?P<labels>[^}]*)\}\s+(?P<value>[-+0-9.eE]+)')
LABEL = re.compile(r'(\w+)="((?:[^"\\]|\\.)*)"')


def parse_xids(text):
    """{uuid: xid} for every GPU whose last Xid is non-zero."""
    out = {}
    for line in text.splitlines():
        m = METRIC.match(line)
        if not m:
            continue
        labels = dict(LABEL.findall(m.group("labels")))
        uuid = labels.get("UUID") or labels.get("uuid")
        try:
            xid = int(float(m.group("value")))
        except ValueError:
            continue
        if uuid and xid:
            out[uuid] = xid
    return out


def device_for_uuid(slices, uuid):
    """(driver, pool, device) advertising this UUID, or None."""
    want = uuid.lower()
    for s in slices:
        spec = s.get("spec", {})
        for d in spec.get("devices", []):
            attr = (d.get("attributes") or {}).get("uuid") or {}
            if str(attr.get("string", "")).lower() == want:
                return spec["driver"], spec["pool"]["name"], d["name"]
    return None


def rule_name(uuid):
    return RULE_PREFIX + re.sub(r"[^a-z0-9-]", "-", uuid.lower()).strip("-")[:240]


def taint_rule(uuid, xid, dev):
    driver, pool, device = dev
    return {
        "apiVersion": "resource.k8s.io/v1",
        "kind": "DeviceTaintRule",
        "metadata": {
            "name": rule_name(uuid),
            "labels": {"app.kubernetes.io/managed-by": MANAGED_BY},
            "annotations": {"remediator.michelecampi.dev/uuid": uuid},
        },
        "spec": {
            "deviceSelector": {"driver": driver, "pool": pool, "device": device},
            "taint": {"key": TAINT_KEY, "value": str(xid), "effect": "NoExecute"},
        },
    }


class Api:
    def __init__(self):
        sa = "/var/run/secrets/kubernetes.io/serviceaccount"
        self.base = "https://%s:%s" % (os.environ["KUBERNETES_SERVICE_HOST"], os.environ["KUBERNETES_SERVICE_PORT"])
        self.token = open(sa + "/token").read().strip()
        self.ctx = ssl.create_default_context(cafile=sa + "/ca.crt")

    def call(self, method, path, body=None):
        req = urllib.request.Request(self.base + path, method=method,
                                     data=None if body is None else json.dumps(body).encode())
        req.add_header("Authorization", "Bearer " + self.token)
        req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, context=self.ctx, timeout=10) as r:
            return json.load(r)


def exporter_endpoints(api, ns, selector, port):
    pods = api.call("GET", "/api/v1/namespaces/%s/pods?labelSelector=%s" % (ns, urllib.request.quote(selector)))
    return ["http://%s:%s/metrics" % (p["status"]["podIP"], port)
            for p in pods.get("items", []) if p.get("status", {}).get("podIP")]


def scrape(url):
    with urllib.request.urlopen(url, timeout=4) as r:
        return r.read().decode()


def step(api, ns, selector, port, fatal, done, log=print, now=time.time):
    """One pass. done: rule names acted on for a fault still reported; a GPU
    whose Xid reads 0 again (reset, or the injection cleared) leaves it, so a
    later fault on the same GPU is acted on again."""
    xids, complete = {}, True
    for url in exporter_endpoints(api, ns, selector, port):
        try:
            xids.update(parse_xids(scrape(url)))
        except (urllib.error.URLError, OSError) as e:
            complete = False
            log(json.dumps({"t": round(now(), 1), "event": "scrape-failed", "url": url, "error": str(e)}))
    if complete:
        done.intersection_update({rule_name(u) for u in xids})
    hits = {u: x for u, x in xids.items() if x in fatal and rule_name(u) not in done}
    if not hits:
        return []
    slices = api.call("GET", "/apis/resource.k8s.io/v1/resourceslices").get("items", [])
    made = []
    for uuid, xid in sorted(hits.items()):
        dev = device_for_uuid(slices, uuid)
        if dev is None:
            log(json.dumps({"t": round(now(), 1), "event": "no-device", "uuid": uuid, "xid": xid}))
            continue
        try:
            api.call("POST", "/apis/resource.k8s.io/v1/devicetaintrules", taint_rule(uuid, xid, dev))
            event = "tainted"
        except urllib.error.HTTPError as e:
            if e.code != 409:
                raise
            event = "already-tainted"
        done.add(rule_name(uuid))
        made.append(rule_name(uuid))
        log(json.dumps({"t": round(now(), 1), "event": event, "uuid": uuid, "xid": xid,
                        "device": "/".join(dev), "rule": rule_name(uuid)}))
    return made


def main():
    ns = os.environ.get("EXPORTER_NAMESPACE", "gpu-dra")
    selector = os.environ.get("EXPORTER_SELECTOR", "app=dcgm-exporter")
    port = os.environ.get("EXPORTER_PORT", "9400")
    period = float(os.environ.get("PERIOD", "5"))
    fatal = {int(x) for x in os.environ.get("FATAL_XIDS", DEFAULT_FATAL).split(",") if x.strip()}
    api = Api()
    done = set()
    print(json.dumps({"t": round(time.time(), 1), "event": "start", "namespace": ns, "selector": selector,
                      "period_s": period, "fatal": sorted(fatal)}), flush=True)
    while True:
        try:
            step(api, ns, selector, port, fatal, done, log=lambda s: print(s, flush=True))
        except Exception as e:  # keep watching; the next pass retries
            print(json.dumps({"t": round(time.time(), 1), "event": "error", "error": repr(e)}), flush=True)
        time.sleep(period)


if __name__ == "__main__":
    sys.exit(main())
