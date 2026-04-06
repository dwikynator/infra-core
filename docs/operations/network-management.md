# Network Management

Ongoing operations guide for the VPC, subnets, firewall rules, and Cloud NAT in this repo. All network infrastructure is managed by the `gcp/modules/network` Terraform module, wired into the production environment via `gcp/environments/production/network.tf`.

> [!IMPORTANT]
> **Always run `terraform plan` before `terraform apply`** for any network change. Misconfigurations here (wrong CIDR ranges, deleted firewall rules) will take down the GKE cluster or cut off the Patroni data layer. Network changes are low-frequency and high-impact.

---

## Current Network Layout

```
VPC: production-vpc
│
└── Subnet: production-vpc-gke-subnet-asia-southeast1   (region: asia-southeast1)
    │
    ├── Primary CIDR:   10.0.0.0/20    → GKE node IPs        (4,096 addresses)
    ├── Secondary CIDR: 10.1.0.0/16    → GKE pod IPs         (65,536 addresses)
    └── Secondary CIDR: 10.2.0.0/20    → GKE service IPs     (4,096 addresses)

Cloud Router: production-vpc-router
Cloud NAT:    production-vpc-nat           (covers the GKE subnet, all IP ranges)

Private Service Networking peering:
  production-vpc-private-ip-alloc  (/16)  → google's managed services network
```

**Firewall rules (managed by the `database` module, attached to `production-vpc`):**

| Rule name | Direction | Protocol/Port | Source | Target |
|---|---|---|---|---|
| `patroni-cluster-ingress` | INGRESS | TCP 5432, 8008 | `10.1.0.0/16` (pod CIDR) | tag: `postgres-db` |
| `patroni-cluster-internal` | INGRESS | TCP 5432, 5433, 8008, 2379, 2380 | tag: `patroni-node` | tag: `patroni-node` |
| `patroni-cluster-iap-ssh` | INGRESS | TCP 22 | `35.235.240.0/20` (GCP IAP) | tag: `patroni-node` |

---

## A. Adding a New Subnet

Use this when you need to isolate a new workload (e.g. a dedicated subnet for database VMs separate from GKE) or expand the network to a second region.

> [!WARNING]
> **CIDR overlap will break routing silently.** Before choosing any new range, check what is already allocated:
> ```bash
> gcloud compute networks subnets list \
>   --network=production-vpc \
>   --project=lycanidas-zero
> ```
> The following ranges are already in use and must not be overlapped:
> - `10.0.0.0/20` — GKE nodes
> - `10.1.0.0/16` — GKE pods
> - `10.2.0.0/20` — GKE services
> - The `/16` block allocated for Private Service Networking

### Step 1: Choose a Safe CIDR Block

Use ranges from the `10.0.0.0/8` private space that don't overlap with what's listed above. Suggested safe ranges:

| Purpose | Suggested CIDR | Size |
|---|---|---|
| Standalone VMs (e.g. DB nodes) | `10.3.0.0/24` | 254 hosts |
| Additional workload subnet | `10.4.0.0/20` | 4,094 hosts |
| Second region GKE nodes | `10.10.0.0/20` | 4,094 hosts |

### Step 2: Add the Subnet to the Network Module

Open `gcp/modules/network/vpc.tf` and add a new `google_compute_subnetwork` resource below the existing GKE subnet:

```hcl
# Example: a standalone subnet for VM workloads (no secondary ranges needed)
resource "google_compute_subnetwork" "vm_subnet" {
  name                     = "${var.network_name}-vm-subnet-${var.region}"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.vm_subnet_cidr   # add this variable (see Step 3)
  private_ip_google_access = true                 # allows VMs to reach Google APIs without a public IP
}
```

> [!NOTE]
> `private_ip_google_access = true` is critical for any subnet whose VMs or pods need to reach GCP APIs (like Secret Manager, Artifact Registry) without a public IP. Always include it.

### Step 3: Add the Variable to the Module

In `gcp/modules/network/variables.tf`, add:

```hcl
variable "vm_subnet_cidr" {
  description = "CIDR block for the standalone VM subnet"
  type        = string
  default     = "10.3.0.0/24"
}
```

### Step 4: Expose the Subnet ID as an Output (if other modules need it)

In `gcp/modules/network/outputs.tf`, add:

```hcl
output "vm_subnet_id"   { value = google_compute_subnetwork.vm_subnet.id }
output "vm_subnet_name" { value = google_compute_subnetwork.vm_subnet.name }
```

### Step 5: Pass the New CIDR from the Environment

In `gcp/environments/production/network.tf`, add the new variable to the module call:

```hcl
module "network" {
  source = "../../modules/network"

  project_id   = var.project_id
  region       = var.region
  network_name = "production-vpc"

  gke_subnet_cidr = "10.0.0.0/20"
  pod_cidr        = "10.1.0.0/16"
  svc_cidr        = "10.2.0.0/20"

  vm_subnet_cidr = "10.3.0.0/24"   # ← new
}
```

### Step 6: Update the Cloud NAT to cover the new subnet

The current Cloud NAT in `gcp/modules/network/nat.tf` uses `LIST_OF_SUBNETWORKS` and only covers `gke_subnet`. If you want VMs in the new subnet to have outbound internet access, add a second `subnetwork` block:

```hcl
resource "google_compute_router_nat" "nat" {
  # ... existing config ...
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.gke_subnet.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  # Add this block for the new subnet:
  subnetwork {
    name                    = google_compute_subnetwork.vm_subnet.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
}
```

### Step 7: Apply

```bash
cd gcp/environments/production/

terraform plan   # Review: should show 1-2 resources to add (subnetwork, maybe NAT update)
terraform apply
```

---

## B. Adding a Firewall Rule

Firewall rules control what traffic can flow inside the VPC. In this setup there are **no inbound rules from the public internet** — all external access goes through the Cloudflare Tunnel (zero inbound exposure). Firewall rules here are only for internal traffic within the VPC.

### Where to add firewall rules

| Scenario | Where to put the rule |
|---|---|
| Allow traffic to/from Patroni VMs | `gcp/modules/database/firewall.tf` (already exists, extend it) |
| Allow a new VPC-internal service to reach Postgres | Extend `patroni-cluster-ingress` source ranges |
| Allow traffic to/from a new standalone VM workload | Create a new `firewall.tf` in the relevant module or add inline in the environment |

### Example: Allow a new VM group to reach Postgres

If you add a new set of VMs (tagged `batch-worker`) that need to connect to Postgres on port 5432, add this to `gcp/modules/database/firewall.tf`:

```hcl
resource "google_compute_firewall" "db_batch_worker" {
  name    = "${var.cluster_name}-batch-worker-ingress"
  network = var.network_id
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["5432"]
  }

  source_tags = ["batch-worker"]   # VMs with this tag can initiate connections
  target_tags = ["postgres-db"]    # VMs with this tag receive the connections
}
```

> [!TIP]
> **Always use `source_tags` + `target_tags` over `source_ranges` for VM-to-VM traffic.** Tags are more precise and survive IP changes. Use `source_ranges` only when the source is not a GCP resource (e.g. the IAP server IP range `35.235.240.0/20`, or a GKE pod CIDR).

### Example: Add a new GCP service to allow-list for Secret Manager access

The Secret Manager doesn't need firewall rules — it's accessed over HTTPS via Private Google Access, which is already enabled (`private_ip_google_access = true`) on the GKE subnet. No firewall changes needed for that pattern.

### Apply firewall changes

```bash
cd gcp/environments/production/

terraform plan   # Review the new firewall resource
terraform apply
```

---

## C. Changing the Cloud NAT Configuration

Cloud NAT provides outbound internet access to the private nodes and pods. You typically only need to touch this if:

- Adding a new subnet that also needs outbound internet (see Section A, Step 6).
- Changing the NAT logging level (currently `ERRORS_ONLY`).
- Reserving a static external IP for the NAT gateway (useful if you need a known egress IP for allowlisting with third-party services).

### Reserve a static external IP for NAT (optional)

By default NAT uses `AUTO_ONLY` (ephemeral IPs that can change). If a third-party API requires you to allowlist a fixed egress IP:

```hcl
# Add to gcp/modules/network/nat.tf

resource "google_compute_address" "nat_ip" {
  name   = "${var.network_name}-nat-ip"
  region = var.region
}

resource "google_compute_router_nat" "nat" {
  # ...
  nat_ip_allocate_option = "MANUAL_ONLY"   # change from AUTO_ONLY
  nat_ips                = [google_compute_address.nat_ip.self_link]
  # ...
}

output "nat_external_ip" {
  value = google_compute_address.nat_ip.address
}
```

> [!NOTE]
> A reserved static external IP costs ~$0.01/hr (~$7.30/month) regardless of NAT traffic. Only switch to `MANUAL_ONLY` if you actually need a stable egress IP.

---

## D. Downstream Dependencies — What Breaks if You Change Networking

Understanding the dependency graph prevents accidental outages when modifying network resources.

```
gcp/modules/network
│
├── network_id       ← consumed by: module.gke, module.database (DB firewall rules)
├── gke_subnet_id    ← consumed by: module.gke (cluster placement + node pool)
├── pod_range_name   ← consumed by: module.gke (ip_allocation_policy)
└── svc_range_name   ← consumed by: module.gke (ip_allocation_policy)
```

| If you change... | Impact |
|---|---|
| `gke_subnet_cidr` | **Destructive.** Terraform will try to recreate the subnet. GKE cluster must be destroyed and rebuilt first (nodes live in this subnet). |
| `pod_cidr` / `svc_cidr` | **Destructive.** Terraform recreates the subnet's secondary ranges. GKE cluster must be rebuilt. |
| `network_name` | **Very destructive.** Renames the VPC — Terraform destroys and recreates the VPC and everything attached to it. |
| Adding a new subnet | Non-destructive. Safe to apply while the cluster is running. |
| Adding a firewall rule | Non-destructive. Takes effect within seconds. |
| Removing a firewall rule | Potentially disruptive. Verify the rule is unused first. |
| Changing NAT `source_subnetwork_ip_ranges_to_nat` | Brief outbound connectivity hiccup during apply. Pods lose outbound internet for ~10 seconds. |

> [!CAUTION]
> **Never rename or resize the GKE subnet or its secondary ranges while the cluster is running.** Terraform will plan a destroy-and-recreate of the subnet, which will fail because the GKE cluster depends on it. The only safe path is: `terraform destroy` the GKE module first, then apply the network change, then rebuild GKE.

---

## Quick Reference: Inspect Current Network State

```bash
# List all subnets in the VPC
gcloud compute networks subnets list \
  --network=production-vpc \
  --project=lycanidas-zero

# List all firewall rules in the project
gcloud compute firewall-rules list \
  --project=lycanidas-zero

# Show details of a specific firewall rule
gcloud compute firewall-rules describe patroni-cluster-ingress \
  --project=lycanidas-zero

# Check the Cloud NAT status and hit counters
gcloud compute routers get-nat-mapping-info production-vpc-router \
  --region=asia-southeast1 \
  --project=lycanidas-zero

# Check what Terraform knows about the current network state
cd gcp/environments/production/
terraform show | grep -A5 "module.network"
```
