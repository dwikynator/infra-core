variable "project_id" { type = string }
variable "region" { type = string }
variable "zone" { type = string }

variable "cluster_name" {
  description = "Name prefix for all DB resources"
  type        = string
  default     = "patroni-cluster"
}

variable "machine_type" {
  description = "VM machine type. Use regular (non-Spot) for DB nodes."
  type        = string
  default     = "e2-small"
}

variable "postgres_disk_size_gb" {
  description = "Size in GB for the Postgres data disk per node"
  type        = number
  default     = 20
}

variable "etcd_disk_size_gb" {
  description = "Size in GB for the etcd SSD disk per node"
  type        = number
  default     = 5
}

variable "subnet_id" {
  description = "The self-link of the GKE subnet (VMs will be placed here)"
  type        = string
}

variable "network_id" {
  description = "The self-link of the VPC network"
  type        = string
}

variable "gke_pod_cidr" {
  description = "The GKE pod IP range allowed to reach Postgres (port 5432)"
  type        = string
  default     = "10.1.0.0/16"
}

variable "pg_admin_password" {
  description = "Password for the 'postgres' superuser. Used by Patroni to manage the cluster."
  type        = string
  sensitive   = true
}

variable "pg_replication_password" {
  description = "Password for the 'replicator' user. Used by replica nodes to stream WAL."
  type        = string
  sensitive   = true
}
