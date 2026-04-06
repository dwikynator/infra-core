# gcp/modules/security/main.tf

# 1. Enable the Secret Manager API for this project
resource "google_project_service" "secretmanager" {
  project            = var.project_id
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

# 2. Dedicated GCP Service Account for ESO
#    This is intentionally separate from the GKE node SA (production-cluster-sa)
#    so we never widen the node SA's permissions.
resource "google_service_account" "eso_sa" {
  project      = var.project_id
  account_id   = "eso-sa"
  display_name = "External Secrets Operator Service Account"

  depends_on = [google_project_service.secretmanager]
}
