output "network_id" { value = google_compute_network.vpc.id }
output "network_name" { value = google_compute_network.vpc.name }
output "gke_subnet_id" { value = google_compute_subnetwork.gke_subnet.id }
output "gke_subnet_name" { value = google_compute_subnetwork.gke_subnet.name }
output "pod_range_name" { value = "pod-ranges" }
output "svc_range_name" { value = "svc-ranges" }
