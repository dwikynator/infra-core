output "eso_sa_email" {
  description = "Email of the ESO GCP Service Account (used to annotate the K8s SA)"
  value       = google_service_account.eso_sa.email
}
