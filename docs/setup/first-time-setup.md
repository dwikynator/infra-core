# First-Time Setup Guide

This is the **disaster-recovery / from-scratch playbook**. Follow this guide when you are setting up this repository against a brand new, empty GCP project — for example, after losing access to the original project, migrating to a new account, or rebuilding the full stack from scratch.

The guide covers every step from local tooling through a fully operational cluster, following the phase ordering of the detailed phase docs in `docs/`.

> [!IMPORTANT]
> **Reference Docs.** This guide is intentionally a condensed command reference. For deep explanations of *why* each step exists, refer to the phase-specific docs:
> - `docs/phase_1_foundation.md` — VPC, GKE, Terraform state
> - `docs/phase_2_data_layer.md` — Patroni HA Postgres, Redis, Pub/Sub, GCS
> - `docs/phase_3_routing_and_security.md` — Cloudflare Tunnel ingress
> - `docs/phase_4_secret_management.md` — External Secrets Operator + GCP Secret Manager
> - `docs/phase_5_service_db_provisioning.md` — `make db-new` / `make db-provision` workflow

---

## Overview

```
[Stage 0] Prerequisites          → Tools + GCP account + APIs + Terraform state bucket
[Stage 1] Phase 1 — Foundation   → VPC + Cloud NAT + GKE cluster (Terraform)
[Stage 2] Phase 2 — Data Layer   → Patroni VMs + HAProxy + Redis + Pub/Sub + GCS (Terraform + kubectl + Helm)
[Stage 3] Phase 3 — Ingress      → Cloudflare Tunnel + cloudflared pods (kubectl)
[Stage 4] Phase 4 — Secrets      → ESO + GCP Secret Manager + ClusterSecretStore (Terraform + Helm + kubectl)
[Stage 5] Phase 5 — DB Users     → make db-new / make db-provision workflow
```

Total time from scratch: roughly **2–3 hours** (plus DNS propagation wait in Stage 3).

---

## Stage 0: Prerequisites

### 0.1 Install Local Tools

All four tools are required before running a single Terraform command.

**Terraform** (Infrastructure as Code engine):
```bash
# macOS
brew tap hashicorp/tap && brew install hashicorp/tap/terraform

# Verify
terraform version
# Expected: Terraform v1.5.x or higher
```

**Google Cloud CLI** (`gcloud`):
```bash
# macOS
brew install --cask google-cloud-sdk

# Verify
gcloud version
```

**`kubectl` and GKE auth plugin** (install via `gcloud` to ensure compatibility):
```bash
gcloud components install kubectl
gcloud components install gke-gcloud-auth-plugin

# Verify
kubectl version --client
```

**Helm** (Kubernetes package manager, needed for Redis and ESO):
```bash
# macOS
brew install helm

# Verify
helm version
```

**`psql` client** (needed for `make db-provision`):
```bash
# macOS — installs only the client, not a server
brew install libpq && brew link --force libpq

# Verify
psql --version
```

### 0.2 Create a GCP Project

1. Go to [https://console.cloud.google.com](https://console.cloud.google.com) and create a new project.
2. Note the **Project ID** (e.g. `lycanidas-zero`). It is auto-generated and globally unique.
3. Link a **billing account** — none of the resources in this stack are free-tier eligible in production quantities.

> [!TIP]
> Set a billing budget alert at $50 and $100 thresholds in **Billing → Budgets & Alerts** before provisioning anything. At ~$1.63/day (Phase 1 only) or ~$3.00/day (full stack), costs accumulate quickly if you forget to destroy.

### 0.3 Authenticate Locally

```bash
# 1. Log into your Google account (opens a browser)
gcloud auth login

# 2. Set the active project
gcloud config set project <YOUR_PROJECT_ID>

# 3. Generate Application Default Credentials (ADC) — what Terraform uses
gcloud auth application-default login

# Verify everything is pointed at the right project
gcloud config list
# Expected: [core] project = <YOUR_PROJECT_ID>
```

### 0.4 Enable Required GCP APIs

Run this once per project before any Terraform commands:

```bash
gcloud services enable \
  compute.googleapis.com \
  container.googleapis.com \
  artifactregistry.googleapis.com \
  pubsub.googleapis.com \
  storage.googleapis.com \
  servicenetworking.googleapis.com \
  secretmanager.googleapis.com \
  iam.googleapis.com \
  cloudresourcemanager.googleapis.com \
  iap.googleapis.com
```

> [!NOTE]
> `iap.googleapis.com` is required for `make db-provision` to open an IAP tunnel to the Patroni VMs. `secretmanager.googleapis.com` will also be enabled by Terraform in Phase 4, but enabling it here avoids a race condition on first `terraform apply`.

### 0.5 Bootstrap the Terraform State Bucket

Terraform needs a GCS bucket to store state *before* it can create anything. This is a chicken-and-egg problem — create it manually once.

```bash
# Replace <YOUR_PROJECT_ID> with your actual Project ID
gcloud storage buckets create gs://tfstate-<YOUR_PROJECT_ID> \
  --project=<YOUR_PROJECT_ID> \
  --location=asia-southeast1 \
  --uniform-bucket-level-access

# Enable versioning so you can recover from accidental state corruption
gcloud storage buckets update gs://tfstate-<YOUR_PROJECT_ID> --versioning
```

Then update `gcp/environments/production/backend.tf` with the bucket name:

```hcl
terraform {
  backend "gcs" {
    bucket = "tfstate-<YOUR_PROJECT_ID>"
    prefix = "terraform/production/state"
  }
}
```

### 0.6 Configure `terraform.tfvars`

Edit `gcp/environments/production/terraform.tfvars` with your actual values. **Do not commit this file to Git.**

```hcl
project_id              = "<YOUR_PROJECT_ID>"
region                  = "asia-southeast1"
zone                    = "asia-southeast1-a"
pg_admin_password       = "<STRONG_RANDOM_PASSWORD>"      # postgres superuser
pg_replication_password = "<DIFFERENT_STRONG_PASSWORD>"   # Patroni replication user
```

> [!CAUTION]
> These passwords end up in Terraform state (the `terraform.tfstate` file in GCS). This is an accepted trade-off for the Patroni cluster infrastructure passwords — they are *not* application-level credentials. Application credentials are managed via `make db-provision` and never touch Terraform state.

### 0.7 Configure `.env.local`

`.env.local` is already in `.gitignore`. Create/update it in the repo root:

```bash
PROJECT_ID=<YOUR_PROJECT_ID>
REGION=asia-southeast1
ZONE=asia-southeast1-a
CLUSTER_NAME=production-cluster

# Patroni VM name — used by make db-provision to open an IAP tunnel.
# Any node works since HAProxy always routes to the primary.
IAP_TUNNEL_HOST=patroni-cluster-node-1

# Postgres admin credentials (same values as terraform.tfvars)
PG_ADMIN_USER=postgres
PG_ADMIN_PASSWORD=<SAME_PG_ADMIN_PASSWORD_AS_TFVARS>
```

---

## Stage 1: Phase 1 — Foundation (VPC + GKE)

All commands run from `gcp/environments/production/`.

```bash
cd gcp/environments/production/

# 1. Initialize Terraform — downloads providers, connects to GCS state bucket
terraform init

# 2. Preview what will be created (safe, no changes made)
terraform plan

# 3. Apply — creates the VPC, subnets, Cloud NAT, and GKE cluster
#    Type "yes" when prompted. Takes ~10 minutes.
terraform apply
```

**What gets created:**
- VPC `production-vpc` with a GKE subnet (`10.0.0.0/20`)
- Secondary IP ranges for pods (`10.1.0.0/16`) and services (`10.2.0.0/20`)
- Cloud Router + Cloud NAT (outbound internet for private nodes)
- Private Service Networking connection (for future managed services)
- GKE private cluster `production-cluster` (zonal, `asia-southeast1-a`)
- Node pool: `e2-standard-2` Spot VMs with autoscaling (1–5 nodes)

### Connect `kubectl` to the Cluster

```bash
gcloud container clusters get-credentials production-cluster \
  --zone=asia-southeast1-a \
  --project=<YOUR_PROJECT_ID>

# Verify — should return at least one Ready node
kubectl get nodes
```

---

## Stage 2: Phase 2 — Data Layer (Patroni + Redis + Pub/Sub + GCS)

Still running from `gcp/environments/production/`.

```bash
terraform apply
```

> [!NOTE]
> If you already ran `terraform apply` in Stage 1, just re-run it. Terraform is idempotent — it detects the new database, pubsub, and storage module blocks and only creates the missing resources.

**What gets created:**
- 3× `e2-small` regular (non-Spot) VMs with reserved static internal IPs
- Separate `pd-ssd` disk per VM for etcd, `pd-standard` disk for Postgres data
- Firewall rules allowing GKE pods → Postgres (port 5432) and intra-cluster replication
- Pub/Sub topics and subscriptions (as defined in `messaging.tf`)
- GCS buckets (as defined in `data.tf`)
- The VM startup script auto-installs and configures etcd + Patroni + PostgreSQL

After apply, note the static node IPs:
```bash
terraform output
# Look for: node1_ip, node2_ip, node3_ip
```

### Deploy HAProxy (Postgres Router) into GKE

HAProxy runs inside GKE and routes `postgres-ha.data-layer:5432` to whichever Patroni node is currently the primary.

**1. Create the `data-layer` namespace:**
```bash
kubectl create namespace data-layer
```

**2. Patch the static IPs into the HAProxy ConfigMap:**

Open `k8s/haproxy-postgres/configmap.yaml` and replace the placeholder `NODE1_IP`, `NODE2_IP`, `NODE3_IP` with the actual values from `terraform output`.

**3. Apply the HAProxy manifests:**
```bash
kubectl apply -f k8s/haproxy-postgres/
```

**4. Verify HAProxy is routing correctly:**
```bash
kubectl get pods -n data-layer
# Expected: haproxy-postgres-* pods in Running state

kubectl logs -l app=haproxy-postgres -n data-layer --tail=20
# Expected: health check logs showing one node passing /primary (HTTP 200)
```

### Deploy Redis into GKE (via Helm)

Redis runs inside GKE using the Bitnami Helm chart. There is no Terraform for this.

```bash
# Add the Bitnami chart repository
helm repo add bitnami https://charts.bitnami.com/bitnami
helm repo update

# Install Redis using the values file
helm install redis bitnami/redis \
  --namespace data-layer \
  --values k8s/redis/values.yaml \
  --wait
```

### Verify the Patroni Cluster Health

Wait ~3–5 minutes after the VMs boot for etcd and Patroni to form quorum, then:

```bash
# SSH into node-1 via IAP (no public IP needed)
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap \
  --zone=asia-southeast1-a \
  --project=<YOUR_PROJECT_ID>

# Inside the VM, check the cluster status
patronictl -c /etc/patroni/patroni.yml list
# Expected: one node as "Leader", two as "Replica", all with "streaming" replication lag

# Exit the SSH session
exit
```

---

## Stage 3: Phase 3 — Ingress (Cloudflare Tunnel)

This stage requires a Cloudflare account and your domain registered at an external registrar (currently: `dwiky.xyz` at Rumahweb).

> [!NOTE]
> Full step-by-step Cloudflare dashboard instructions are in `docs/phase_3_routing_and_security.md`. This section summarizes the command steps only.

### 3.1 Transfer DNS to Cloudflare (One-Time)

1. Add `dwiky.xyz` to Cloudflare (free plan).
2. Copy the two Cloudflare nameservers shown (e.g. `amy.ns.cloudflare.com`).
3. In the Rumahweb client area → Domain → My Domains → Manage → Nameservers → switch to Custom and paste both.
4. Wait 1–2 hours for propagation. Cloudflare will email you when it's active.

Verify:
```bash
dig +short NS dwiky.xyz @1.1.1.1
# Expected: two entries ending in .ns.cloudflare.com
```

### 3.2 Create a Cloudflare Tunnel

1. In Cloudflare dashboard → Zero Trust → Networks → Tunnels → **Create a Tunnel**.
2. Name it `production-gke-tunnel`.
3. Copy the `--token <TOKEN_VALUE>` from the shown command.

### 3.3 Create the Kubernetes Namespaces

```bash
kubectl create namespace production
```

> [!NOTE]
> If the `production` namespace already exists (e.g. from a prior run), this command will return an error — that is safe to ignore.

### 3.4 Deploy the Tunnel Token Secret

```bash
# Never commit this to Git
kubectl create secret generic cloudflared-tunnel-token \
  --from-literal=token=<YOUR_TUNNEL_TOKEN> \
  --namespace=production
```

Also update `.env.local` with the token:
```bash
TUNNEL_TOKEN=<YOUR_TUNNEL_TOKEN>
```

### 3.5 Deploy `cloudflared`

```bash
kubectl apply -f k8s/cloudflared/deployment.yaml

# Watch the pods come up
kubectl get pods -l app=cloudflared -n production -w

# Verify the tunnel connected (look for "Registered tunnel connection" lines)
kubectl logs -l app=cloudflared -n production --tail=20
```

Once the Cloudflare dashboard shows the tunnel as **Healthy**, configure Public Hostnames in the Cloudflare dashboard. Refer to `docs/phase_3_routing_and_security.md § Step 5` for the exact routing table.

---

## Stage 4: Phase 4 — Secret Management (ESO + GCP Secret Manager)

### 4.1 Apply the Security Terraform Module

From `gcp/environments/production/`:

```bash
terraform apply
```

This creates the `eso-sa` GCP Service Account, grants it `secretmanager.secretAccessor`, and sets up the Workload Identity binding. After apply:

```bash
terraform output eso_sa_email
# Expected: eso-sa@<YOUR_PROJECT_ID>.iam.gserviceaccount.com
```

### 4.2 Install External Secrets Operator (via Helm)

```bash
helm repo add external-secrets https://charts.external-secrets.io
helm repo update

helm install external-secrets external-secrets/external-secrets \
  --namespace external-secrets \
  --create-namespace \
  --wait

# Verify three pods are running
kubectl get pods -n external-secrets
```

### 4.3 Create the ESO Kubernetes Service Account

Update `k8s/eso/ksa.yaml` — the annotation must match the email from `terraform output eso_sa_email`:

```yaml
annotations:
  iam.gke.io/gcp-service-account: eso-sa@<YOUR_PROJECT_ID>.iam.gserviceaccount.com
```

Apply:
```bash
kubectl apply -f k8s/eso/ksa.yaml
```

### 4.4 Deploy the ClusterSecretStore

Update `k8s/eso/cluster-secret-store.yaml` with your project ID and cluster details, then:

```bash
kubectl apply -f k8s/eso/cluster-secret-store.yaml

# Wait ~10 seconds, then verify it's Valid
kubectl get clustersecretstore gcp-secret-manager
# Expected: STATUS=Valid, READY=True
```

### 4.5 Push Secrets to GCP Secret Manager

For each service secret that needs to exist in GCP, use the `gcloud` CLI. **Never create secret values via Terraform** (they would appear in `terraform.tfstate`).

```bash
# Example for a new service secret
gcloud secrets create <secret-name> \
  --replication-policy=automatic \
  --project=<YOUR_PROJECT_ID>

echo -n "<the-actual-value>" | gcloud secrets versions add <secret-name> \
  --data-file=- \
  --project=<YOUR_PROJECT_ID>
```

### 4.6 Apply ExternalSecret Manifests

For each service, apply its `ExternalSecret` manifest from `k8s/eso/`:

```bash
kubectl apply -f k8s/eso/

# Verify all ExternalSecrets are synced
kubectl get externalsecret -n production
# Expected: STATUS=SecretSynced, READY=True for all
```

---

## Stage 5: Phase 5 — Service Database Provisioning

### 5.1 Verify IAP Access to Patroni

Before running `make db-provision`, confirm you can reach the cluster via IAP:

```bash
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap \
  --zone=asia-southeast1-a \
  --project=<YOUR_PROJECT_ID> \
  -- echo "IAP OK"
# Expected: "IAP OK" printed
```

If this fails, enable IAP for the Compute Engine API:
```bash
gcloud services enable iap.googleapis.com --project=<YOUR_PROJECT_ID>
```

### 5.2 Provision Databases for All Services

For each service listed in `databases/*.yaml`:

```bash
# First time: runs interactively to generate a new inventory file
make db-new

# Then commit it (see databases/*.yaml), open a PR, merge, then:
make db-provision
```

`make db-provision` is **idempotent** — safe to run multiple times. Already-provisioned roles are skipped.

### 5.3 Apply ExternalSecret Manifests for DB Credentials

After provisioning, each service needs an `ExternalSecret` to pull its DB credentials from GCP Secret Manager into the cluster:

```bash
kubectl apply -f k8s/eso/<service>-db-external-secret.yaml

# Verify sync
kubectl get externalsecret -n production
```

### 5.4 Apply Service Deployments

```bash
kubectl apply -f k8s/<service>/deployment.yaml
kubectl rollout status deployment/<service> -n production
# Expected: "successfully rolled out"
```

---

## Final Verification Checklist

Run through this checklist once all stages are complete:

```bash
# 1. GKE nodes are healthy
kubectl get nodes
# Expected: all nodes in Ready state

# 2. Patroni cluster has a leader
gcloud compute ssh patroni-cluster-node-1 \
  --tunnel-through-iap --zone=asia-southeast1-a --project=<YOUR_PROJECT_ID> \
  -- "patronictl -c /etc/patroni/patroni.yml list"
# Expected: 1 Leader, 2 Replica, all streaming

# 3. HAProxy is alive and routing
kubectl get pods -n data-layer
# Expected: haproxy-postgres-* and redis-* pods Running

# 4. Cloudflare Tunnel is connected
kubectl get pods -l app=cloudflared -n production
# Expected: 2 Running pods

# 5. ESO ClusterSecretStore is valid
kubectl get clustersecretstore gcp-secret-manager
# Expected: STATUS=Valid READY=True

# 6. All ExternalSecrets are synced
kubectl get externalsecret -A
# Expected: STATUS=SecretSynced READY=True for all rows

# 7. Public HTTPS endpoints are responding
curl -s https://api.dwiky.xyz/auth/healthz
curl -s https://api.dwiky.xyz/booking/healthz
# Expected: HTTP 200 responses from your services
```

---

## Teardown (Cost Optimization)

If you are not actively using the infrastructure, you can destroy compute resources to stop billing. The Terraform state bucket and any GCS data survive the destroy.

```bash
cd gcp/environments/production/
terraform destroy
# Type "yes" when prompted. Takes ~10 minutes.
```

> [!WARNING]
> `terraform destroy` will delete the Patroni VMs and their attached disks. **All Postgres data is lost.** The GCS bucket and Secret Manager secrets are not managed by Terraform destroy (they are independent GCP resources or use `prevent_destroy`). Always confirm your data is backed up before destroying.

After destroying, you will need to re-run this entire guide from Stage 1 to rebuild. The setup is designed to be fully repeatable.
