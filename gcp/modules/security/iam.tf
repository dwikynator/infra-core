# 1. Grant ESO SA read-only access to all secrets in this project.
#    secretAccessor allows reading secret values but NOT creating or deleting them.
resource "google_project_iam_member" "eso_secret_accessor" {
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.eso_sa.email}"
}

# 2. Workload Identity binding.
#    This tells GCP: "When the Kubernetes Service Account 'eso-ksa' in namespace
#    'external-secrets' makes an API call, treat it as eso-sa@GCP."
#    No JSON keys, no secrets, no credential rotation needed.
resource "google_service_account_iam_member" "eso_workload_identity" {
  service_account_id = google_service_account.eso_sa.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${var.eso_namespace}/${var.eso_ksa_name}]"
}
