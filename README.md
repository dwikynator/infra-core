# Infra-Core Platform

This repository manages the production-grade Infrastructure as Code (IaC) and Kubernetes platform for the microservices ecosystem. It provides a secure, highly-available, and cost-optimized foundation built on Google Cloud Platform (GCP) and Kubernetes (GKE).

## Overview

The platform is designed around several core principles:
- **Zero Inbound Exposure:** The cluster has no public external IPs. All traffic flows over secure, outbound-only Cloudflare Tunnels.
- **Cost Optimization:** GKE node pools utilize Spot instances with automatic fallback algorithms, while stateful workloads run on appropriately-sized standard VMs.
- **GitOps Secrets:** No plaintext secrets are stored in Git. GCP Secret Manager provides the source of truth, securely injected into pods via the External Secrets Operator and Workload Identity.
- **Idempotent Provisioning:** New databases and roles are provisioned dynamically via `make` scripts using Terraform-provisioned infrastructure as a base.
- **Modular Terraform:** Core infrastructure is logically separated into decoupled modules (`network`, `gke`, `database`, `security`, `storage`, `pubsub`) for safe, blast-radius isolated updates.

---

## Architecture Diagram

The following diagram illustrates the relationship between the external internet, the GKE cluster, the managed data layer, and securely injected secrets.

```mermaid
graph TD
    %% Define Styles
    classDef cf fill:#f38020,stroke:#d66000,stroke-width:2px,color:white;
    classDef gcp fill:#4285f4,stroke:#2b63cb,stroke-width:2px,color:white;
    classDef k8s fill:#326ce5,stroke:#1e4cba,stroke-width:2px,color:white;
    classDef vm fill:#34a853,stroke:#208239,stroke-width:2px,color:white;
    classDef file fill:#fbbc04,stroke:#c89600,stroke-width:2px,color:black;

    User(["👤 User / Client"]) -->|HTTPS| CF["Cloudflare Edge"]:::cf
    
    subgraph "Google Cloud Platform (VPC: production-vpc)"
        
        subgraph "GKE Private Cluster"
            direction TB
            TunnelPod["⚙️ cloudflared Pods"]:::k8s
            
            subgraph "Services Namespace (e.g. production)"
                Svc1["📦 Microservice Pod"]:::k8s
                Svc2["📦 Microservice Pod"]:::k8s
            end
            
            subgraph "Data Layer Namespace"
                HAProxy["⚖️ HAProxy Pods"]:::k8s
                Redis["🗄️ Redis (Helm)"]:::k8s
            end
            
            subgraph "External Secrets Namespace"
                ESO["🔒 ESO Controller"]:::k8s
                K8sSecret["🔑 K8s Secrets"]:::k8s
            end
            
            TunnelPod --"Routes Traffic"--> Svc1
            TunnelPod --"Routes Traffic"--> Svc2
            
            Svc1 --"Reads Env"--> K8sSecret
            Svc2 --"Reads Env"--> K8sSecret
            
            Svc1 --"Port 5432"--> HAProxy
            Svc2 --"Port 5432"--> HAProxy
            
            Svc1 --"Port 6379"--> Redis
        end

        subgraph "GCE VMs (Stateful)"
            direction LR
            Patroni1[("🐘 Patroni Node 1\nLeader")]:::vm
            Patroni2[("🐘 Patroni Node 2\nReplica")]:::vm
            Patroni3[("🐘 Patroni Node 3\nReplica")]:::vm
        end

        subgraph "GCP Managed Services"
            SM{"🛡️ GCP Secret Manager"}:::gcp
            PUB{"📨 Pub/Sub"}:::gcp
            GCS{"🪣 Cloud Storage"}:::gcp
        end

        %% Connections
        CF == "Outbound Secure Tunnel" === TunnelPod
        
        HAProxy -->|"Routes to Leader\nPort 5432"| Patroni1
        
        Patroni1 -.Replication.-> Patroni2
        Patroni1 -.Replication.-> Patroni3
        
        ESO --"Workload Identity Sync"--> SM
        ESO --"Creates"--> K8sSecret
        
        Svc1 --"Events"--> PUB
        Svc2 --"Media"--> GCS
    end
    
    %% Local provisioning flow
    Dev(["👨‍💻 Developer"]) -. "make db-new / provision" .-> Patroni1
    Dev -. "Writes DB Credentials" .-> SM

    style User fill:#555,stroke:#333,stroke-width:2px,color:white;
    style Dev fill:#555,stroke:#333,stroke-width:2px,color:white;
```

---

## Documentation

This repository relies on comprehensive playbooks to ensure reliable infrastructure management. If you are starting fresh, begin with the Setup guide. For day-to-day work, rely on the Operations guides.

### 🚀 Bootstrap & Setup
* [**First-Time Setup Guide**](docs/setup/first-time-setup.md) — The complete "from-scratch" disaster recovery playbook for rebuilding this entire architecture on an empty GCP project. Covers local tooling, manual bootstrapping, and order-of-operations.

### 🛠️ Ongoing Operations
* [**Network Management**](docs/operations/network-management.md) — Managing the VPC, subnets (CIDR ranges), Cloud NAT, and Firewall rules.
* [**Compute Management**](docs/operations/compute-management.md) — Operating GKE node pools (Spot vs Standard, sizing, taints/tolerations), standalone VMs, and performing safe Patroni cluster size upgrades.
* [**Routing Management**](docs/operations/routing.md) — Exposing new microservices to the public internet using Cloudflare Zero Trust Tunnels, and rotating tunnel tokens.
* [**Secret Management**](docs/operations/secret-management.md) — The lifecycle of a secret: injecting values into GCP Secret Manager, mapping them via ESO `ExternalSecrets`, and securely exposing them to pods.
* [**App Infrastructure**](docs/operations/app-infrastructure.md) — The `make db-provision` workflow for dynamically creating isolated databases, plus wiring GCS buckets and Pub/Sub topics into the cluster.

---

## Tech Stack

- **Infrastructure as Code:** Terraform v1.5+
- **Cloud Provider:** Google Cloud Platform (GCP)
- **Container Orchestration:** Google Kubernetes Engine (GKE)
- **Ingress & WAF:** Cloudflare Zero Trust (cloudflared)
- **Database:** PostgreSQL via Patroni & etcd (HA configured VMs)
- **Secret Management:** External Secrets Operator (ESO) + GCP Secret Manager
- **Local Tooling:** `make`, `gcloud`, `kubectl`, `helm`

---

## Directory Structure

```text
.
├── databases/           # Declarative configs for dynamic PostgreSQL user/db provisioning
├── docs/                # Comprehensive playbooks and phase implementation guides
├── gcp/                 # Terraform infrastructure definition
│   ├── environments/    # Live environments (e.g., production)
│   └── modules/         # Reusable infra components (network, gke, database, pubsub)
├── k8s/                 # Kubernetes manifests (deployments, ESO, Cloudflare, HAProxy)
├── scripts/             # Bash/Python scripts backing the `make db-*` toolkit
└── Makefile             # Developer entrypoints (db-new, db-provision)
```
