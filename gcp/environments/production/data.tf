# ── Phase 2: Patroni Distributed Postgres Cluster ─────────────────────────────
# Risk A: 3 static internal IPs are reserved inside this module BEFORE VMs are
# created. The IPs are stable across terraform destroy/apply cycles.
# Risk B: The startup script (db_startup.sh.tpl) detects new vs. rejoin state.
# Risk C: Each VM gets a separate pd-ssd disk exclusively for etcd data.
module "database" {
  source     = "../../modules/database"
  project_id = var.project_id
  region     = var.region
  zone       = var.zone

  cluster_name          = var.db_cluster_name
  machine_type          = "e2-small"
  postgres_disk_size_gb = 20
  etcd_disk_size_gb     = 5

  subnet_id    = module.network.gke_subnet_id
  network_id   = module.network.network_id
  gke_pod_cidr = "10.1.0.0/16"

  pg_admin_password       = var.pg_admin_password
  pg_replication_password = var.pg_replication_password

  depends_on = [module.network]
}

# ── Note: HAProxy and Redis are NOT managed by Terraform ─────────────────────
# After terraform apply:
#   1. Get node IPs: terraform output
#   2. Patch IPs into k8s/haproxy-postgres/configmap.yaml
#   3. kubectl apply -f k8s/haproxy-postgres/
#   4. helm install redis bitnami/redis --values k8s/redis/values.yaml
