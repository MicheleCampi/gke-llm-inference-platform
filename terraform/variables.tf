variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region (e.g. us-central1)"
  type        = string
  default     = "us-central1"
}

variable "cluster_name" {
  description = "Base name for the cluster, VPC and subnet"
  type        = string
  default     = "capstone-inference"
}

variable "subnet_cidr" {
  description = "Primary subnet CIDR"
  type        = string
  default     = "10.0.0.0/20"
}

variable "gpu_type" {
  description = "GPU accelerator type"
  type        = string
  default     = "nvidia-l4"
}

variable "gpu_machine_type" {
  description = "GPU machine type (L4 -> G2 family)"
  type        = string
  default     = "g2-standard-4"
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
  description = "GPU node pool zones; the autoscaler picks one with capacity"
  type        = list(string)
  default     = ["us-central1-a", "us-central1-b", "us-central1-c"]
}

variable "authorized_networks" {
  description = "CIDRs that may reach the control plane besides the cluster's nodes. Set at apply time with TF_VAR_authorized_networks; empty: nodes only."
  type = list(object({
    cidr_block   = string
    display_name = string
  }))
  default   = []
  sensitive = true
}

variable "gpu_dra" {
  description = "GPU pool for DRA (live A-033, terraform/sessions/a033.tfvars). Off by default."
  type        = bool
  default     = false
}

variable "release_channel" {
  description = "GKE release channel. RAPID only for sessions that need Kubernetes 1.37 (A-033)."
  type        = string
  default     = "REGULAR"
}
