# gcp/modules/security/variables.tf

variable "project_id" {
  description = "The GCP Project ID"
  type        = string
}

variable "eso_ksa_name" {
  description = "Name of the Kubernetes Service Account that ESO will use"
  type        = string
  default     = "eso-ksa"
}

variable "eso_namespace" {
  description = "The K8s namespace where ESO is installed"
  type        = string
  default     = "external-secrets"
}
