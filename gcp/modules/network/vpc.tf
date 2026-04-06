# VPC Network
resource "google_compute_network" "vpc" {
  name                    = var.network_name
  auto_create_subnetworks = false
  project                 = var.project_id
}

# Subnetwork specifically for GKE with secondary ranges
resource "google_compute_subnetwork" "gke_subnet" {
  name                     = "${var.network_name}-gke-subnet-${var.region}"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.gke_subnet_cidr
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pod-ranges"
    ip_cidr_range = var.pod_cidr
  }

  secondary_ip_range {
    range_name    = "svc-ranges"
    ip_cidr_range = var.svc_cidr
  }
}
