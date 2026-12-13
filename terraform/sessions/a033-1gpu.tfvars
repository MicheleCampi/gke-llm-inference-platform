# Live A-033, one-GPU variant (BUDGET B-012): Google refused a second L4
# (NVIDIA_L4_GPUS us-central1 and GPUS_ALL_REGIONS both 1, increase to 2
# denied 13/12). Same pool as a033.tfvars with a single node; the session
# runs with GPU_NODES=1 (runbook section "One GPU").
release_channel    = "RAPID"
gpu_dra            = true
min_gpu_nodes      = 1
max_gpu_nodes      = 1
gpu_node_locations = ["us-central1-c"]
