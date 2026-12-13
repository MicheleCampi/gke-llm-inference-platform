#!/usr/bin/env python3
"""Check the planned GPU pool of a session (terraform show -json on stdin)
against its tfvars (argv[1]). For a DRA session (gpu_dra = true) the pool
must be fixed: node_count = min_gpu_nodes, no autoscaling block, driver
installation disabled, no taint. The first A-033 session (2026-12-13) had a
pool of 0 nodes: autoscaling min 1 is not a node count, and with DRA no Pod
asks the autoscaler for a GPU.
"""
import json
import re
import sys

ADDR = "module.gke_gpu.google_container_node_pool.gpu"


def tfvars(path):
    out = {}
    for line in open(path):
        m = re.match(r'^\s*(\w+)\s*=\s*(.+?)\s*$', line)
        if m:
            out[m.group(1)] = m.group(2).strip('"')
    return out


def main():
    vars_ = tfvars(sys.argv[1])
    plan = json.load(sys.stdin)
    pools = [c for c in plan.get("resource_changes", []) if c["address"] == ADDR]
    if len(pools) != 1:
        print("FAIL %s: %d planned %s" % (sys.argv[1], len(pools), ADDR))
        return 1
    after = pools[0]["change"]["after"] or {}
    errors = []
    if vars_.get("gpu_dra") == "true":
        want = int(vars_["min_gpu_nodes"])
        if after.get("node_count") != want:
            errors.append("node_count %r, want %d" % (after.get("node_count"), want))
        if after.get("autoscaling"):
            errors.append("autoscaling block present: %r" % after["autoscaling"])
        nc = (after.get("node_config") or [{}])[0]
        drv = [g.get("gpu_driver_installation_config", [{}])[0].get("gpu_driver_version")
               for g in nc.get("guest_accelerator", [])]
        if drv != ["INSTALLATION_DISABLED"]:
            errors.append("gpu_driver_version %r" % drv)
        if nc.get("taint"):
            errors.append("taint %r" % nc["taint"])
    for e in errors:
        print("FAIL %s: %s" % (sys.argv[1], e))
    if not errors:
        print("ok %s: node_count=%r autoscaling=%r" % (sys.argv[1], after.get("node_count"), after.get("autoscaling")))
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
