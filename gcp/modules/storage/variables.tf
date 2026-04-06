variable "project_id" {
  description = "The GCP project ID"
  type        = string
}

variable "region" {
  description = "The GCP region for the bucket"
  type        = string
}

variable "buckets" {
  description = "Map of bucket name suffixes to their configuration"
  type = map(object({
    storage_class      = string
    versioning_enabled = bool
    lifecycle_age_days = optional(number, 30)
  }))
  default = {}
}

variable "project_prefix" {
  description = "A prefix string (usually project_id) to ensure bucket names are globally unique"
  type        = string
}
