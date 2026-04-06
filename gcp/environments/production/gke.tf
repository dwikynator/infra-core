module "gke" {
  source = "../../modules/gke"

  project_id   = var.project_id
  location     = var.zone
  cluster_name = "production-cluster"

  network_id     = module.network.network_id
  gke_subnet_id  = module.network.gke_subnet_id
  pod_range_name = module.network.pod_range_name
  svc_range_name = module.network.svc_range_name

  depends_on = [module.network]
}
