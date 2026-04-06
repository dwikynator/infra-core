# ── Firewall: allow GKE pods → Postgres, Patroni API, etcd ───────────────────
resource "google_compute_firewall" "db_ingress" {
  name    = "${var.cluster_name}-ingress"
  network = var.network_id
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["5432", "8008"]
  }

  # Allow only from GKE pod CIDR — not from the entire internet
  source_ranges = [var.gke_pod_cidr]
  target_tags   = ["postgres-db"]
}

# ── Firewall: allow intra-cluster replication between the 3 DB VMs ───────────
resource "google_compute_firewall" "db_internal" {
  name    = "${var.cluster_name}-internal"
  network = var.network_id
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["5432", "5433", "8008", "2379", "2380"]
  }

  source_tags = ["patroni-node"]
  target_tags = ["patroni-node"]
}

resource "google_compute_firewall" "db_iap_ssh" {
  name    = "${var.cluster_name}-iap-ssh"
  network = var.network_id
  project = var.project_id
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
  source_ranges = ["35.235.240.0/20"] # GCP IAP server-side IP range
  target_tags   = ["patroni-node"]
}
