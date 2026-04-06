variable "project_id" {
  description = "The GCP Project ID"
  type        = string
}

variable "region" {
  description = "The default GCP region"
  type        = string
  default     = "asia-southeast1"
}

variable "zone" {
  description = "The default GCP zone"
  type        = string
  default     = "asia-southeast1-a"
}

variable "environment" {
  description = "Environment name (e.g. production)"
  type        = string
  default     = "production"
}

variable "db_cluster_name" {
  description = "Name prefix for all Patroni DB resources"
  type        = string
  default     = "patroni-cluster"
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
