# Compute Management

Ongoing operations guide for GKE clusters, node pools, and standalone GCE VMs. This repo has two kinds of compute: **GKE nodes** (managed by `gcp/modules/gke`) and **Patroni database VMs** (managed by `gcp/modules/database`). They have different operational rules.

---

## Current Compute Layout

```
GKE Cluster: production-cluster  (zonal: asia-southeast1-a)
│
└── Node Pool: production-cluster-node-pool
    ├── Machine type:  e2-standard-2   (2 vCPU, 8GB RAM)
    ├── Disk:          50GB pd-standard
    ├── Scheduling:    Spot (preemptible — ~70% cheaper, may be evicted)
    ├── Autoscaling:   min=1, max=5
    ├── Auto-repair:   enabled
    ├── Auto-upgrade:  enabled
    └── Workload Identity mode: GKE_METADATA

GCE VMs: Patroni HA Postgres Cluster
├── patroni-cluster-node-1   (e2-small, asia-southeast1-a)  — static IP from terraform output
├── patroni-cluster-node-2   (e2-small, asia-southeast1-a)  — static IP from terraform output
└── patroni-cluster-node-3   (e2-small, asia-southeast1-a)  — static IP from terraform output
    ├── Scheduling:    Regular (NOT Spot — eviction breaks etcd quorum)
    ├── Restart:       automatic_restart = true
    ├── Disks per node:
    │   ├── Boot disk:    20GB pd-standard  (Ubuntu 22.04 LTS)
    │   ├── etcd disk:     5GB pd-ssd       → /var/lib/etcd
    │   └── Postgres disk: 20GB pd-standard → /var/lib/postgresql/16/main
    └── Tags: patroni-node, postgres-db, db-cluster
```

---

## A. Adjusting GKE Node Pool Settings

Changes to the node pool are done in `gcp/modules/gke/cluster.tf`. Most are non-destructive (Terraform performs a rolling node replacement).

### A1. Change the machine type

Edit `gcp/modules/gke/cluster.tf`, the `node_config` block:

```hcl
node_config {
  spot         = true
  machine_type = "e2-standard-4"   # was: e2-standard-2
  disk_size_gb = 50
  disk_type    = "pd-standard"
  # ... rest unchanged
}
```

Then apply from `gcp/environments/production/`:

```bash
terraform plan   # Should show: node pool will be replaced (rolling)
terraform apply
```

> [!NOTE]
> Changing `machine_type` forces Terraform to destroy and recreate the node pool. GKE drains each node before terminating it, so running pods are rescheduled to surviving nodes first. With `autoscaling` enabled and `min_node_count = 1`, there is always at least one node available during the roll.

**Common machine type reference for this region (`asia-southeast1`):**

| Machine | vCPU | RAM | Spot $/hr | Use case |
|---|---|---|---|---|
| `e2-micro` | 0.25 | 1GB | ~$0.002 | Too small for real workloads |
| `e2-small` | 0.5 | 2GB | ~$0.004 | Patroni/etcd only (no GKE) |
| `e2-standard-2` | 2 | 8GB | ~$0.02 | **Current** — development/staging |
| `e2-standard-4` | 4 | 16GB | ~$0.04 | Light production load |
| `e2-standard-8` | 8 | 32GB | ~$0.08 | Heavy workloads / multiple services |

### A2. Adjust autoscaling boundaries

Edit the `autoscaling` block in `gcp/modules/gke/cluster.tf`:

```hcl
autoscaling {
  min_node_count = 2   # was: 1 — keep 2 nodes always up for HA
  max_node_count = 8   # was: 5 — allow more scale-out headroom
}
```

Apply:
```bash
terraform apply
```

> [!TIP]
> Increasing `min_node_count` to `2` is the right move before going to production with real traffic. With `min=1`, a single Spot eviction can briefly bring the cluster to 0 running nodes while a replacement starts.

### A3. Switch from Spot to Standard (non-preemptible) nodes

If you experience too many Spot evictions disrupting services, switch to standard pricing:

```hcl
node_config {
  spot = false   # was: true
  # ... rest unchanged
}
```

> [!WARNING]
> Standard `e2-standard-2` nodes cost ~$0.067/hr ($1.61/day) vs Spot's ~$0.020/hr ($0.48/day). Switching to standard triples the node cost. Only do this if Spot eviction frequency is actually causing production impact.

### A4. Resize the node boot disk

```hcl
node_config {
  disk_size_gb = 100   # was: 50
  disk_type    = "pd-ssd"  # optional: upgrade to SSD for better I/O
  # ...
}
```

---

## B. Adding a New Node Pool

Add a second node pool to the existing cluster — for example, a dedicated pool for batch workloads with different machine specs, or a pool with taints to isolate specific services.

### Step 1: Add the new node pool resource to `gcp/modules/gke/cluster.tf`

```hcl
# New pool: dedicated for batch/heavy workloads
resource "google_container_node_pool" "batch_nodes" {
  name     = "${var.cluster_name}-batch-pool"
  location = var.location
  cluster  = google_container_cluster.primary.name

  node_config {
    spot         = true
    machine_type = "e2-standard-4"
    disk_size_gb = 100
    disk_type    = "pd-standard"

    service_account = google_service_account.gke_sa.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    labels = {
      cluster  = var.cluster_name
      workload = "batch"
    }

    # Taint: only pods with a matching toleration will be scheduled here
    taint {
      key    = "workload"
      value  = "batch"
      effect = "NO_SCHEDULE"
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  autoscaling {
    min_node_count = 0   # Scale to zero when no batch jobs are running
    max_node_count = 3
  }
}
```

### Step 2: Apply

```bash
cd gcp/environments/production/
terraform plan   # Review: should show 1 new google_container_node_pool
terraform apply
```

### Step 3: Schedule a pod on the new pool

There are three mechanisms for controlling which node pool a pod lands on. They work at different levels of precision and are often combined.

#### Option A — `nodeSelector` (simplest, exact match)

`nodeSelector` is a flat key/value match against node labels. The node pool defined in Step 1 sets `workload = "batch"` on its nodes, so:

```yaml
spec:
  nodeSelector:
    workload: "batch"   # must match a label set in node_config.labels in Terraform
```

The pod is only scheduled on nodes where **all** listed labels match. If no matching node is available, the pod stays `Pending`.

> [!NOTE]
> `nodeSelector` alone is necessary but not sufficient for pool isolation. Without a matching `taint + toleration`, other pods (that don't need the batch pool) can still land on batch nodes — wasting expensive capacity.

---

#### Option B — Taints + Tolerations (isolation, not attraction)

A **taint** on the node pool repels pods that don't explicitly tolerate it. The Step 1 pool uses:
```hcl
taint {
  key    = "workload"
  value  = "batch"
  effect = "NO_SCHEDULE"
}
```

The pod must declare a matching toleration to be allowed onto those nodes:

```yaml
spec:
  tolerations:
    - key: "workload"
      operator: "Equal"
      value: "batch"
      effect: "NoSchedule"
```

> [!IMPORTANT]
> A toleration alone does **not** guarantee the pod lands on the batch pool — it just means it's *allowed* there. Combine it with `nodeSelector` or `nodeAffinity` to also *attract* the pod to the right pool.

The full combination for exclusive scheduling on the batch pool:

```yaml
spec:
  tolerations:
    - key: "workload"
      operator: "Equal"
      value: "batch"
      effect: "NoSchedule"
  nodeSelector:
    workload: "batch"
```

---

#### Option C — `nodeAffinity` (flexible rules, recommended for production)

`nodeAffinity` is the more expressive replacement for `nodeSelector`. It supports `required` (hard) and `preferred` (soft) rules, and operators like `In`, `NotIn`, `Exists`, `Gt`.

**Required (hard) — pod must land on a batch node, otherwise stay Pending:**

```yaml
spec:
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: workload
                operator: In
                values:
                  - batch
```

**Preferred (soft) — prefer the batch pool, but fall back to any node if unavailable:**

```yaml
spec:
  affinity:
    nodeAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100          # 1–100; higher = stronger preference
          preference:
            matchExpressions:
              - key: workload
                operator: In
                values:
                  - batch
```

> [!TIP]
> Use `preferred` with `weight: 100` for best-effort pool placement (e.g. "prefer the batch pool for cost reasons but don't block if it's scaled to zero"). Use `required` only when the workload genuinely cannot run elsewhere.

**Combining `required` nodeAffinity + toleration (the production-grade pattern):**

```yaml
spec:
  tolerations:
    - key: "workload"
      operator: "Equal"
      value: "batch"
      effect: "NoSchedule"
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: workload
                operator: In
                values:
                  - batch
```

This pattern is the most robust:
- The **toleration** removes the taint barrier so the pod is allowed on batch nodes.
- The **required nodeAffinity** attracts the pod exclusively to batch nodes and rejects all others.
- No `nodeSelector` needed — `nodeAffinity.required` replaces it with more flexible semantics.

---

#### Scheduling mechanism comparison

| Mechanism | Direction | Flexibility | Use when |
|---|---|---|---|
| `nodeSelector` | Attract (hard) | Low — exact label match only | Simple cases, pool has no taint |
| `tolerations` | Allow (remove barrier) | Low — no attraction, just permission | Always needed alongside a tainted pool |
| `nodeAffinity.required` | Attract (hard) | High — `In`, `NotIn`, `Exists`, ranges | Production: must land on specific pool |
| `nodeAffinity.preferred` | Attract (soft) | High — weighted, falls back gracefully | Best-effort placement, can run elsewhere |

---

## C. Adding a Standalone GCE VM

For non-Kubernetes compute (e.g. a cron host, a bastion for debugging, or a new service that runs as a raw VM). Standalone VMs are **not** part of an existing module — add them either as a new Terraform module or inline in the environment.

### C1. Create a new Terraform file in the production environment

Create `gcp/environments/production/vms.tf`:

```hcl
# Example: a lightweight cron/job runner VM
resource "google_service_account" "cron_vm_sa" {
  account_id   = "cron-vm-sa"
  display_name = "Cron VM Service Account"
  project      = var.project_id
}

resource "google_compute_instance" "cron_vm" {
  name         = "cron-runner"
  machine_type = "e2-micro"
  zone         = var.zone
  project      = var.project_id

  # Use Spot if the workload tolerates interruption, regular if not
  scheduling {
    preemptible       = true    # Spot pricing (~$0.002/hr for e2-micro)
    automatic_restart = false   # Must be false for Spot VMs
    on_host_maintenance = "TERMINATE"
  }

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = 20
      type  = "pd-standard"
    }
  }

  network_interface {
    # Place in the same GKE subnet — no public IP
    subnetwork = module.network.gke_subnet_id
    # No access_config = no public IP, outbound via Cloud NAT
  }

  service_account {
    email  = google_service_account.cron_vm_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  # Tag if it needs specific firewall rules
  tags = ["cron-runner"]

  metadata = {
    # Optional: inline startup script
    startup-script = <<-EOT
      #!/usr/bin/env bash
      apt-get update -y && apt-get install -y curl
    EOT
  }
}
```

> [!NOTE]
> **Do not use `metadata_startup_script` for complex multi-step initialization.** Use the `templatefile()` pattern (as seen in the Patroni module) to inject variables into a `.tpl` file in a `templates/` directory. Keeping long scripts inline in `.tf` files is hard to read and impossible to syntax-check.

### C2. Grant the VM access to GCP services (Workload-Identity-like IAM)

GCE VMs authenticate to GCP services using their attached Service Account. Grant only the permissions the VM actually needs:

```hcl
# Example: allow the cron VM to read secrets from Secret Manager
resource "google_project_iam_member" "cron_vm_secret_reader" {
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.cron_vm_sa.email}"
}

# Example: allow the cron VM to write to a specific GCS bucket
resource "google_storage_bucket_iam_member" "cron_vm_bucket_writer" {
  bucket = "<your-bucket-name>"
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.cron_vm_sa.email}"
}
```

### C3. Apply

```bash
cd gcp/environments/production/
terraform plan
terraform apply
```

### C4. SSH into the new VM (via IAP — no public IP needed)

```bash
gcloud compute ssh cron-runner \
  --tunnel-through-iap \
  --zone=asia-southeast1-a \
  --project=lycanidas-zero
```

> [!NOTE]
> IAP SSH requires the `iap.googleapis.com` API to be enabled and the connecting user to have `roles/iap.tunnelResourceAccessor`. The IAP firewall rule (`35.235.240.0/20 → TCP 22`) is already provisioned by the database module for Patroni nodes — if adding a new VM that needs IAP access, add the tag `patroni-node` (to reuse the existing rule) **or** create a new dedicated firewall rule for it.

---

## D. Modifying the Patroni Cluster VMs

> [!CAUTION]
> The Patroni cluster runs a live HA PostgreSQL database. **Terraform changes to `gcp/modules/database/compute.tf` can trigger VM recreation, which if done to all three nodes simultaneously will cause total data loss.** Always make changes one node at a time and verify Patroni quorum after each step.

### D1. Resize the Postgres data disk

The Postgres data disk starts at 20GB (`postgres_disk_size_gb = 20` in `data.tf`). When it fills up, you need to expand it.

**GCP allows online disk expansion** (no downtime, no VM restart needed):

```bash
# Resize all three Postgres disks via gcloud (outside Terraform, so state matches after)
for NODE in node-1 node-2 node-3; do
  gcloud compute disks resize patroni-cluster-${NODE}-postgres \
    --size=50 \
    --zone=asia-southeast1-a \
    --project=lycanidas-zero
done

# Then resize the filesystem on each VM (online, no downtime)
for VM in patroni-cluster-node-1 patroni-cluster-node-2 patroni-cluster-node-3; do
  gcloud compute ssh "$VM" \
    --tunnel-through-iap \
    --zone=asia-southeast1-a \
    --project=lycanidas-zero \
    -- "sudo resize2fs /dev/disk/by-id/google-postgres-disk"
done
```

Then sync Terraform state to match:

```hcl
# gcp/environments/production/data.tf
module "database" {
  # ...
  postgres_disk_size_gb = 50   # update to match actual disk size
}
```

```bash
cd gcp/environments/production/
terraform apply   # Terraform will reconcile state — no actual disk resize happens (already done)
```

### D2. Upgrade the VM machine type

Changing the Patroni VM machine type requires a **stop → resize → start** cycle. Do this **one node at a time** to avoid losing quorum.

```bash
# Step 1: Let Patroni gracefully demote the node if it's the leader, then stop it
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap --zone=asia-southeast1-a --project=lycanidas-zero \
  -- "sudo patronictl -c /etc/patroni/patroni.yml switchover --master node-1 --candidate node-2 --force || true"

# Step 2: Stop the VM
gcloud compute instances stop patroni-cluster-node-1 \
  --zone=asia-southeast1-a --project=lycanidas-zero

# Step 3: Resize the machine type
gcloud compute instances set-machine-type patroni-cluster-node-1 \
  --machine-type=e2-medium \
  --zone=asia-southeast1-a --project=lycanidas-zero

# Step 4: Start the VM
gcloud compute instances start patroni-cluster-node-1 \
  --zone=asia-southeast1-a --project=lycanidas-zero

# Step 5: Verify the node rejoined the cluster (wait ~60s for etcd rejoins)
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap --zone=asia-southeast1-a --project=lycanidas-zero \
  -- "patronictl -c /etc/patroni/patroni.yml list"
# Expected: node-1 shows as "Replica" with "streaming" lag
```

Repeat for node-2 and node-3. Once all three are done, update Terraform to match:

```hcl
# gcp/environments/production/data.tf
module "database" {
  # ...
  machine_type = "e2-medium"   # was: e2-small
}
```

```bash
terraform apply   # Reconciles state — no actual changes since VM is already resized
```

### D3. Check the Patroni cluster health at any time

```bash
# Quick health check — SSH into any node
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap \
  --zone=asia-southeast1-a \
  --project=lycanidas-zero \
  -- "patronictl -c /etc/patroni/patroni.yml list"
```

Expected healthy output:
```
+ Cluster: patroni-cluster (xxxxxxxxxxxxxxx) +----+-----------+
| Member | Host        | Role    | State   | TL | Lag in MB |
+--------+-------------+---------+---------+----+-----------+
| node-1 | 10.0.0.6    | Leader  | running |  1 |           |
| node-2 | 10.0.0.4    | Replica | running |  1 |         0 |
| node-3 | 10.0.0.5    | Replica | running |  1 |         0 |
+--------+-------------+---------+---------+----+-----------+
```

---

## E. Updating the HAProxy ConfigMap

HAProxy is how GKE pods reach Postgres. Its configuration lives in `k8s/haproxy-postgres/configmap.yaml`. The three `server` lines reference the static Patroni node IPs from `terraform output`.

### When to update HAProxy

You only need to touch HAProxy if:
- The static node IPs changed (they shouldn't — they are reserved by Terraform and stable across reboots and destroy/apply cycles).
- You are rebuilding the infrastructure from scratch and need to repopulate the IPs.
- You are adjusting health-check timing (`inter`, `fall`, `rise`).

### Update the IPs after a fresh `terraform apply`

```bash
cd gcp/environments/production/

# Get the current static IPs
NODE1=$(terraform output -raw node1_ip)
NODE2=$(terraform output -raw node2_ip)
NODE3=$(terraform output -raw node3_ip)

echo "node-1: $NODE1"
echo "node-2: $NODE2"
echo "node-3: $NODE3"
```

Open `k8s/haproxy-postgres/configmap.yaml` and update the three `server` lines with these values:

```yaml
server node-1 <NODE1_IP>:5432 check port 8008 inter 2s fall 2 rise 2
server node-2 <NODE2_IP>:5432 check port 8008 inter 2s fall 2 rise 2
server node-3 <NODE3_IP>:5432 check port 8008 inter 2s fall 2 rise 2
```

Apply and trigger a rolling restart so HAProxy pods reload the config:

```bash
kubectl apply -f k8s/haproxy-postgres/configmap.yaml
kubectl rollout restart deployment/haproxy-postgres -n data-layer
kubectl rollout status deployment/haproxy-postgres -n data-layer
# Expected: "successfully rolled out"
```

Verify HAProxy is routing correctly by checking its logs:

```bash
kubectl logs -l app=haproxy-postgres -n data-layer --tail=30
# Look for health-check lines — only the current Leader should show an accepted connection
# Replica nodes will show HTTP 503 on /primary (expected — they are not the write target)
```

---

## Quick Reference

```bash
# List all GKE node pools and their sizes
gcloud container node-pools list \
  --cluster=production-cluster \
  --zone=asia-southeast1-a \
  --project=lycanidas-zero

# List all GCE VM instances (Patroni nodes, any other VMs)
gcloud compute instances list --project=lycanidas-zero

# Check current GKE node status (from kubectl)
kubectl get nodes -o wide

# Check all pods across all namespaces
kubectl get pods -A

# Check Patroni cluster health (from any patroni node)
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap \
  --zone=asia-southeast1-a \
  --project=lycanidas-zero \
  -- "patronictl -c /etc/patroni/patroni.yml list"

# Check HAProxy is healthy
kubectl get pods -n data-layer
kubectl logs -l app=haproxy-postgres -n data-layer --tail=20
```
