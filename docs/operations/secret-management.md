# Secret Management

Operations guide for managing secrets in this repo. All sensitive runtime values (passwords, API keys, DSN strings) flow through a single pipeline:

```
GCP Secret Manager  →  External Secrets Operator (ESO)  →  K8s Secret  →  Pod env var
```

No plaintext secrets are committed to Git. No JSON key files exist. ESO authenticates to GCP via Workload Identity using the `eso-sa` GCP Service Account, bridged to the `eso-ksa` Kubernetes Service Account in the `external-secrets` namespace.

---

## Infrastructure Overview

```
GCP Secret Manager (lycanidas-zero)
│  secrets created via `gcloud` — NEVER via terraform
│
│  Consumed by:
▼
ESO Controller Pod  (namespace: external-secrets)
  KSA: eso-ksa  ──── Workload Identity ────►  GCP SA: eso-sa@lycanidas-zero.iam.gserviceaccount.com
  ClusterSecretStore: gcp-secret-manager        IAM role: secretmanager.secretAccessor (read-only)
│
│  Watches: ExternalSecret objects
▼
K8s Secret  (namespace: production)
  creationPolicy: Owner  → ESO owns the lifecycle
  refreshInterval: 1h    → re-fetched every hour
│
▼
Pod (envFrom: secretRef)
  env vars injected at pod start, not live-reloaded
```

**Key files:**

| File | Purpose |
|---|---|
| `gcp/modules/security/` | Terraform: ESO GCP SA + Workload Identity binding + Secret Manager API |
| `gcp/environments/production/security.tf` | Wires the security module, outputs `eso_sa_email` |
| `k8s/eso/ksa.yaml` | KSA annotated with GCP SA email |
| `k8s/eso/cluster-secret-store.yaml` | Tells ESO to use GCP Secret Manager as backend |
| `k8s/eso/<service>-external-secret.yaml` | Maps GCP secret(s) → K8s Secret per service |

---

## A. Adding a New Secret

Use this when a service needs a new API key, third-party credential, or any other sensitive value that doesn't come from `make db-provision`.

### A1. Create the secret container in GCP

```bash
gcloud secrets create <secret-name> \
  --replication-policy=automatic \
  --project=lycanidas-zero
```

> [!CAUTION]
> **Never use `terraform apply` with a `google_secret_manager_secret_version` resource that has a `secret_data` field.** Terraform stores all resource attributes in `terraform.tfstate`. Any `secret_data` value would be written to the state file in GCP — readable by anyone with GCS access to the state bucket. Always use `gcloud` to set secret values.

### A2. Set the secret value (first version)

```bash
# Pipe the value via stdin — avoids shell history and temp files
echo -n "the-actual-secret-value" | gcloud secrets versions add <secret-name> \
  --data-file=- \
  --project=lycanidas-zero
```

> [!NOTE]
> Always use `echo -n` (no trailing newline). A hidden `\n` at the end of a password can cause subtle authentication failures that are hard to debug.

Verify it was created:

```bash
gcloud secrets versions list <secret-name> --project=lycanidas-zero
# Expected: one row with STATE=ENABLED, VERSION=1
```

### A3. Create the ExternalSecret manifest

ESO needs to know which GCP secret to fetch and what to name the key inside the resulting K8s Secret. There are two patterns depending on the secret's shape:

---

#### Pattern 1: Flat scalar value (API key, password, token)

Use `data` with `remoteRef` — maps a single GCP secret to a single key in the K8s Secret.

Create `k8s/eso/<service>-external-secret.yaml`:

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: <service>-secrets
  namespace: production
spec:
  refreshInterval: 1h

  secretStoreRef:
    name: gcp-secret-manager
    kind: ClusterSecretStore

  target:
    name: <service>-secrets       # name of the K8s Secret ESO will create
    creationPolicy: Owner         # deleting this ExternalSecret also deletes the K8s Secret

  data:
    - secretKey: STRIPE_API_KEY          # key name inside the K8s Secret (becomes env var name)
      remoteRef:
        key: booking-service-stripe-key  # name of the secret in GCP Secret Manager
        version: latest
    
    - secretKey: SENDGRID_API_KEY
      remoteRef:
        key: booking-service-sendgrid-key
        version: latest
```

The resulting K8s Secret will have two keys: `STRIPE_API_KEY` and `SENDGRID_API_KEY`. These become environment variables in the pod via `envFrom`.

---

#### Pattern 2: JSON blob (DB credentials from `make db-provision`)

Use `dataFrom` with `extract` — decodes a JSON object and promotes each top-level key as a separate K8s Secret entry. This is the pattern for `make db-provision` credentials, which are stored as:

```json
{"username": "...", "password": "...", "host": "...", "port": "...", "dbname": "..."}
```

Create `k8s/eso/<service>-db-external-secret.yaml`:

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: <service>-db-credentials
  namespace: production
spec:
  refreshInterval: 1h

  secretStoreRef:
    name: gcp-secret-manager
    kind: ClusterSecretStore

  target:
    name: <service>-db-credentials
    creationPolicy: Owner

  dataFrom:
    - extract:
        key: <service>-api-db-credentials   # GCP Secret Manager secret name (created by make db-provision)
        version: latest
```

The resulting K8s Secret will have five keys: `username`, `password`, `host`, `port`, `dbname`.

---

### A4. Apply the ExternalSecret and verify

```bash
kubectl apply -f k8s/eso/<service>-external-secret.yaml

# Wait ~5 seconds, then check sync status
kubectl get externalsecret <service>-secrets -n production
# Expected:
# NAME               STORE                REFRESH-INTERVAL   STATUS         READY
# <service>-secrets  gcp-secret-manager   1h                 SecretSynced   True

# Confirm the K8s Secret was created with the expected keys
kubectl describe secret <service>-secrets -n production
# Under "Data": lists all keys (values are hidden)
```

**If STATUS is not `SecretSynced`:**

```bash
kubectl describe externalsecret <service>-secrets -n production
# Look at the "Events" section at the bottom for the error message
```

Common failure reasons:

| Error message | Cause | Fix |
|---|---|---|
| `could not find secret ... in project` | GCP secret name typo, or secret doesn't exist yet | Run Step A1/A2 first |
| `permission denied` | `eso-sa` doesn't have `secretAccessor` role | Check `gcp/modules/security/iam.tf` and re-apply Terraform |
| `ClusterSecretStore not ready` | ESO controller is not healthy | Check `kubectl get pods -n external-secrets` |
| `unable to validate store` | Workload Identity binding not propagated yet | Wait 60s and retry |

### A5. Mount the secret into a pod

```yaml
# In k8s/<service>/deployment.yaml
spec:
  template:
    spec:
      containers:
        - name: <service>
          envFrom:
            - secretRef:
                name: <service>-secrets   # all keys become env vars
          env:
            - name: PORT
              value: "8080"              # non-secret config stays as plain env
```

> [!IMPORTANT]
> **Pods do not live-reload secrets injected via `envFrom`.** When the K8s Secret value is updated (e.g. after a rotation), you must restart the pods to pick up the new value. ESO updates the K8s Secret automatically within `refreshInterval` (1h), but the running pod's environment is frozen at start time.

---

## B. Rotating a Secret

Secret rotation never requires touching Terraform or Kubernetes manifests — only GCP Secret Manager and a pod restart.

### B1. Add a new version to GCP Secret Manager

```bash
echo -n "new-stronger-password" | gcloud secrets versions add <secret-name> \
  --data-file=- \
  --project=lycanidas-zero
```

The old version (version 1) is still `ENABLED`. Both versions coexist until you explicitly disable or destroy the old one.

### B2. Optionally disable the old version

```bash
# List all versions to find the old version number
gcloud secrets versions list <secret-name> --project=lycanidas-zero

# Disable the previous version (keeps it recoverable but ESO won't use it)
gcloud secrets versions disable 1 \
  --secret=<secret-name> \
  --project=lycanidas-zero
```

> [!NOTE]
> `version: latest` in the ExternalSecret manifest always resolves to the latest **enabled** version. Disabling an old version is optional but recommended to keep the GCP console clean and prevent accidental use.

### B3. Force an immediate ESO sync (skip the 1h wait)

```bash
kubectl annotate externalsecret <secret-name> \
  -n production \
  force-sync=$(date +%s) \
  --overwrite
```

This triggers ESO to re-fetch immediately. Verify the K8s Secret was updated:

```bash
kubectl get secret <service>-secrets -n production \
  -o jsonpath='{.data.<KEY_NAME>}' | base64 -d
# Should print the NEW value
```

### B4. Restart the affected pods

```bash
kubectl rollout restart deployment/<service> -n production
kubectl rollout status deployment/<service> -n production
# Expected: "successfully rolled out"
```

The new pods start with the updated secret value in their environment.

---

## C. Checking the Health of the ESO Stack

Run these checks whenever secrets aren't reaching pods as expected.

```bash
# 1. ESO controller pods are running
kubectl get pods -n external-secrets
# Expected: 3 pods (controller, cert-controller, webhook) all 1/1 Running

# 2. ClusterSecretStore is Valid and Ready
kubectl get clustersecretstore gcp-secret-manager
# Expected: STATUS=Valid  READY=True

# 3. All ExternalSecrets are synced
kubectl get externalsecret -n production
# Expected: STATUS=SecretSynced  READY=True for every row

# 4. Detailed status for a specific ExternalSecret
kubectl describe externalsecret <name> -n production
# Check the "Status > Conditions" and "Events" sections

# 5. Verify a K8s Secret has the expected keys (not values)
kubectl describe secret <name> -n production

# 6. Decode a specific key for debugging (use sparingly — value is printed to terminal)
kubectl get secret <name> -n production \
  -o jsonpath='{.data.<KEY>}' | base64 -d
```

---

## D. Deleting a Secret

Follow this order to avoid orphaned resources.

### Step 1: Remove the `ExternalSecret` manifest from Git and delete it from the cluster

```bash
# Delete from cluster
kubectl delete externalsecret <name> -n production

# Because creationPolicy: Owner, the K8s Secret is also automatically deleted.
# Verify:
kubectl get secret <name> -n production
# Expected: "not found"
```

### Step 2: Remove the secret from GCP Secret Manager

```bash
# Delete all versions and the secret container
gcloud secrets delete <secret-name> --project=lycanidas-zero
# Type "y" when prompted
```

### Step 3: Remove the `envFrom` reference from the deployment

Update `k8s/<service>/deployment.yaml` to remove the `secretRef`, then apply:

```bash
kubectl apply -f k8s/<service>/deployment.yaml
kubectl rollout status deployment/<service> -n production
```

> [!WARNING]
> **Delete in order: ExternalSecret → GCP Secret → Deployment update.** If you delete the GCP secret first, ESO will immediately mark the ExternalSecret as `SecretSyncedError` and may delete the K8s Secret (because `creationPolicy: Owner` causes ESO to garbage-collect when it can't sync). Pods referencing that K8s Secret via `envFrom` will then fail to schedule on restart.

---

## Quick Reference

```bash
# ── GCP Secret Manager ──────────────────────────────────────────────────────────

# Create a new secret container
gcloud secrets create <name> --replication-policy=automatic --project=lycanidas-zero

# Set / rotate a secret value
echo -n "<value>" | gcloud secrets versions add <name> --data-file=- --project=lycanidas-zero

# List all secrets
gcloud secrets list --project=lycanidas-zero

# List versions of a secret (check which are ENABLED)
gcloud secrets versions list <name> --project=lycanidas-zero

# Read a secret value (for debugging only)
gcloud secrets versions access latest --secret=<name> --project=lycanidas-zero

# Disable an old version
gcloud secrets versions disable <version-number> --secret=<name> --project=lycanidas-zero

# Delete a secret entirely
gcloud secrets delete <name> --project=lycanidas-zero

# ── Kubernetes / ESO ────────────────────────────────────────────────────────────

# Check ESO controller health
kubectl get pods -n external-secrets

# Check ClusterSecretStore status
kubectl get clustersecretstore gcp-secret-manager

# List all ExternalSecrets and their sync status
kubectl get externalsecret -n production

# Force an immediate re-sync of an ExternalSecret
kubectl annotate externalsecret <name> -n production force-sync=$(date +%s) --overwrite

# Restart pods after a rotation
kubectl rollout restart deployment/<service> -n production
```
