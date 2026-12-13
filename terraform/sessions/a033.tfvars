# Live A-033 (BUDGET B-012): two L4 nodes for DRA, one zone, fixed size,
# Kubernetes 1.37 (DeviceTaintRule resource.k8s.io/v1 is GA in 1.37).
# Used by apply.yml with the input session=a033; preflight re-reads the
# RAPID default version and L4 capacity of the zone.
release_channel    = "RAPID"
gpu_dra            = true
min_gpu_nodes      = 2
max_gpu_nodes      = 2
gpu_node_locations = ["us-central1-c"]
