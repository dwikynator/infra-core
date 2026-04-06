module "security" {
  source = "../../modules/security"

  project_id    = var.project_id
  eso_namespace = "external-secrets"
  eso_ksa_name  = "eso-ksa"
}

output "eso_sa_email" {
  description = "ESO GCP SA email — copy this into k8s/eso/ksa.yaml"
  value       = module.security.eso_sa_email
}
