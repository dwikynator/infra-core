locals {
  node_names = ["node-1", "node-2", "node-3"]
}

resource "google_compute_address" "db" {
  for_each     = toset(local.node_names)
  name         = "${var.cluster_name}-${each.key}-ip"
  subnetwork   = var.subnet_id
  address_type = "INTERNAL"
  region       = var.region
  project      = var.project_id
}

# etcd is fsync-heavy. Sharing a disk with Postgres causes heartbeat timeouts
# and spurious leader re-elections. pd-ssd gives etcd the low-latency I/O it needs.
resource "google_compute_disk" "etcd" {
  for_each = toset(local.node_names)
  name     = "${var.cluster_name}-${each.key}-etcd"
  type     = "pd-ssd"
  size     = var.etcd_disk_size_gb
  zone     = var.zone
  project  = var.project_id
}

# ── Postgres data disk (pd-standard — cost-efficient for sequential I/O) ─────
resource "google_compute_disk" "postgres" {
  for_each = toset(local.node_names)
  name     = "${var.cluster_name}-${each.key}-postgres"
  type     = "pd-standard"
  size     = var.postgres_disk_size_gb
  zone     = var.zone
  project  = var.project_id
}

# ── 3x Regular (non-Spot) VM instances ───────────────────────────────────────
resource "google_compute_instance" "db" {
  for_each     = toset(local.node_names)
  name         = "${var.cluster_name}-${each.key}"
  machine_type = var.machine_type
  zone         = var.zone
  project      = var.project_id

  # Regular VM: no preemptible, no spot — never forcibly terminated by GCP
  scheduling {
    preemptible         = false
    automatic_restart   = true
    on_host_maintenance = "MIGRATE"
  }

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = 20
      type  = "pd-standard"
    }
  }

  # Risk C: attach dedicated etcd SSD disk
  attached_disk {
    source      = google_compute_disk.etcd[each.key].self_link
    device_name = "etcd-disk"
  }

  # Postgres data disk
  attached_disk {
    source      = google_compute_disk.postgres[each.key].self_link
    device_name = "postgres-disk"
  }

  network_interface {
    subnetwork = var.subnet_id
    # Risk A: assign the pre-reserved static internal IP
    network_ip = google_compute_address.db[each.key].address
    # No access_config block = no public IP
  }

  # Inject the startup script. Terraform templating passes all 3 static IPs
  # and the node's own name so the script can configure itself.
  metadata_startup_script = templatefile(
    "${path.module}/templates/db_startup.sh.tpl",
    {
      node_name               = each.key
      node1_ip                = google_compute_address.db["node-1"].address
      node2_ip                = google_compute_address.db["node-2"].address
      node3_ip                = google_compute_address.db["node-3"].address
      pg_admin_password       = var.pg_admin_password
      pg_replication_password = var.pg_replication_password
      cluster_name            = var.cluster_name
    }
  )

  tags = ["patroni-node", "postgres-db", "db-cluster"]
}
