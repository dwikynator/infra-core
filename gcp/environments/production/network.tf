module "network" {
  source = "../../modules/network"

  project_id   = var.project_id
  region       = var.region
  network_name = "production-vpc"

  gke_subnet_cidr = "10.0.0.0/20" # allows up to 4,096 IPs for nodes
  pod_cidr    = "10.1.0.0/16" # allows up to 65,536 IPs for pods
  svc_cidr    = "10.2.0.0/20" # allows up to 4,096 IPs for services
}
