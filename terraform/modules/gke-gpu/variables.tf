variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region for the regional cluster (e.g. us-central1)"
  type        = string
}

variable "cluster_name" {
  description = "GKE cluster name"
  type        = string
}

variable "network" {
  description = "VPC self-link or name (created by the root module, passed in)"
  type        = string
}

variable "subnetwork" {
  description = "Subnet self-link or name"
  type        = string
}

variable "release_channel" {
  description = "GKE release channel: RAPID, REGULAR, STABLE"
  type        = string
  default     = "REGULAR"
}

variable "gpu_machine_type" {
  description = "Machine type for the GPU node pool (L4 requires the G2 family)"
  type        = string
  default     = "g2-standard-4"
}

variable "gpu_type" {
  description = "GPU accelerator type"
  type        = string
  default     = "nvidia-l4"
}

variable "gpu_count" {
  description = "GPUs per node"
  type        = number
  default     = 1
}

# LATEST, not DEFAULT: vLLM images from v0.33.0 are CUDA 13.0 only and need
# an NVIDIA driver >= 580.65.06. On Container-Optimized OS the DEFAULT driver
# for NVIDIA_L4 is the R535 branch (535.288.01 in the COS GPU driver table
# read on 2026-12-07), LATEST is R580 (580.126.09). The image disables CUDA
# forward compatibility (VLLM_ENABLE_CUDA_COMPATIBILITY=0), so on R535 the
# engine would not start. ci/validate.sh fails if this default moves.
variable "gpu_driver_version" {
  description = "GKE-managed driver version: DEFAULT, LATEST, INSTALLATION_DISABLED. LATEST is the R580 branch that CUDA 13 images need."
  type        = string
  default     = "LATEST"

  validation {
    condition     = contains(["DEFAULT", "LATEST", "INSTALLATION_DISABLED"], var.gpu_driver_version)
    error_message = "gpu_driver_version must be DEFAULT, LATEST or INSTALLATION_DISABLED."
  }
}

variable "min_gpu_nodes" {
  description = "Minimum GPU nodes across all zones (0 = scale-to-zero)"
  type        = number
  default     = 0
}

variable "max_gpu_nodes" {
  description = "Maximum GPU nodes across all zones"
  type        = number
  default     = 1
}

variable "gpu_node_locations" {
  description = "Zones the GPU node pool may use; the autoscaler picks one with capacity"
  type        = list(string)
  default     = ["us-central1-a", "us-central1-b", "us-central1-c"]
}

# --- System node pool (CPU): runs ArgoCD, the operator and Alloy. ---
variable "system_machine_type" {
  description = "Machine type for the CPU system node pool"
  type        = string
  default     = "e2-standard-2"
}
variable "system_min_nodes" {
  description = "Minimum system-pool nodes (per zone)"
  type        = number
  default     = 1
}
variable "system_max_nodes" {
  description = "Maximum system-pool nodes (per zone)"
  type        = number
  default     = 1
}
variable "system_node_locations" {
  description = "System-pool zones. One zone = 1 node (no HA, lowest cost)"
  type        = list(string)
  default     = ["us-central1-a"]
}

variable "authorized_networks" {
  description = "CIDRs that may reach the control plane besides the cluster's nodes. Empty: nodes only."
  type = list(object({
    cidr_block   = string
    display_name = string
  }))
  default = []
}

variable "resource_labels" {
  description = "GCE resource labels on the cluster"
  type        = map(string)
  default = {
    environment = "lab"
    managed-by  = "terraform"
    team        = "platform"
    cost-center = "inference"
    project     = "llm-inference"
  }
}

variable "gpu_flex_start" {
  description = "Provision GPU nodes with flex-start: a scale-up without capacity waits instead of failing"
  type        = bool
  default     = true
}

variable "gpu_max_run_duration" {
  description = "Lifetime of each GPU node, then GKE stops it (e.g. 14400s = 4 h, the session limit)"
  type        = string
  default     = "14400s"
}

# Live A-033 (docs/runbooks/live-a033-dra-gpu-fault.md): GPUs through DRA.
# Off by default: the pool stays the device-plugin, flex-start, R580 pool.
variable "gpu_dra" {
  description = "GPU pool for DRA: GKE driver installation disabled, no default device plugin, no flex-start."
  type        = bool
  default     = false
}
