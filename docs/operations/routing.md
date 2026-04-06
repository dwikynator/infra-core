# Routing Management

Operations guide for managing public ingress into the GKE cluster. This repo uses **Cloudflare Tunnel** as the sole ingress mechanism — there is no GCP Load Balancer, no NodePort, no public IP anywhere on the cluster.

---

## Architecture Overview

```
Internet
  │  HTTPS (Cloudflare-managed TLS)
  ▼
Cloudflare Edge (Free tier)
  │  Zero Trust → Networks → Tunnels → production-gke-tunnel
  │  Public Hostname rules:
  │    api.dwiky.xyz/auth/*    → http://dummy-auth.production.svc.cluster.local:8080
  │    api.dwiky.xyz/booking/* → http://dummy-booking.production.svc.cluster.local:8081
  │
  │  Outbound tunnel (established by cloudflared pod, not inbound)
  ▼
GKE: namespace production
  └── cloudflared Deployment (2 replicas, pinned to cloudflare/cloudflared:2025.4.0)
        │  reads: Secret cloudflared-tunnel-token (key: token)
        │  4 connections per replica to Cloudflare edge
        │
        ├──► Service: dummy-auth    (ClusterIP, port 8080)
        └──► Service: dummy-booking (ClusterIP, port 8081)
```

**Security property:** There are zero inbound firewall rules from the internet. The `cloudflared` pod *initiates* outbound connections to Cloudflare. Attackers cannot port-scan the cluster because it has no listening public IP.

**Current route table** (configured in Cloudflare Zero Trust dashboard):

| Public URL | Internal K8s DNS | Port |
|---|---|---|
| `api.dwiky.xyz/auth/*` | `http://dummy-auth.production.svc.cluster.local` | `8080` |
| `api.dwiky.xyz/booking/*` | `http://dummy-booking.production.svc.cluster.local` | `8081` |

---

## A. Exposing a New Service via Cloudflare Tunnel

This is the most common Day-2 routing task. Adding a new service requires two independent steps: deploying the service into GKE, and adding a route in the Cloudflare dashboard.

### A1. Deploy the new service to GKE

Create `k8s/<service>/service.yaml` with **type `ClusterIP`** — this is mandatory. Any other type (`NodePort`, `LoadBalancer`) would expose the service externally before Cloudflare can protect it.

```yaml
# k8s/<service>/service.yaml
apiVersion: v1
kind: Service
metadata:
  name: <service>              # used as the DNS hostname inside the cluster
  namespace: production
  labels:
    app: <service>
spec:
  type: ClusterIP              # MUST be ClusterIP — not NodePort or LoadBalancer
  selector:
    app: <service>
  ports:
    - name: http
      port: <PORT>
      targetPort: <PORT>
      protocol: TCP
```

Apply the service (and its deployment):

```bash
kubectl apply -f k8s/<service>/service.yaml
kubectl apply -f k8s/<service>/deployment.yaml

# Confirm the service is running and has a ClusterIP assigned
kubectl get svc <service> -n production
# Expected: TYPE=ClusterIP, CLUSTER-IP=10.2.x.x (from the svc secondary range)

# Confirm pods are Ready
kubectl get pods -l app=<service> -n production
```

The internal DNS name will be:
```
http://<service>.production.svc.cluster.local:<PORT>
```

### A2. Add a Public Hostname route in Cloudflare

1. Go to [https://one.dash.cloudflare.com](https://one.dash.cloudflare.com)
2. Navigate to **Networks → Tunnels → `production-gke-tunnel` → Edit → Public Hostnames**
3. Click **Add a public hostname**
4. Fill in the fields:

| Field | Value |
|---|---|
| Subdomain | `api` |
| Domain | `dwiky.xyz` |
| Path | `/<service-path>` (e.g. `/notifications`) |
| Type | `HTTP` |
| URL | `http://<service>.production.svc.cluster.local:<PORT>` |

5. Click **Save hostname**

The route is live within **~30 seconds** — no pod restarts, no `cloudflared` redeployment needed. The `cloudflared` process automatically picks up new routes from Cloudflare's control plane.

> [!IMPORTANT]
> Cloudflare automatically creates a CNAME DNS record for the public hostname in your zone. You do **not** need to manually add any DNS records in the Cloudflare dashboard for this.

### A3. Test the new route

```bash
# Health check
curl -sv https://api.dwiky.xyz/<service-path>/healthz

# Verify TLS is Cloudflare-issued
curl -v --head https://api.dwiky.xyz/<service-path>/healthz 2>&1 | grep -i "issuer"
# Expected: Cloudflare Inc ECC CA-3

# Confirm path isolation (a wrong path should return Cloudflare's 404)
curl -s https://api.dwiky.xyz/nonexistent-path
# Expected: Cloudflare 404 — not a response from your service
```

---

## B. Removing a Service Route

When a service is being decommissioned or temporarily taken offline.

### B1. Remove the Public Hostname from Cloudflare

1. Go to **Zero Trust → Networks → Tunnels → `production-gke-tunnel` → Edit → Public Hostnames**
2. Find the route for the service
3. Click the **three-dot menu → Delete**

The route is removed immediately from Cloudflare's edge. The Cloudflare-managed CNAME DNS record is also automatically cleaned up.

### B2. Delete the Kubernetes resources

```bash
kubectl delete -f k8s/<service>/service.yaml
kubectl delete -f k8s/<service>/deployment.yaml
```

> [!NOTE]
> You can remove the Cloudflare route without deleting the Kubernetes resources (useful for temporarily disabling public access while keeping the service running internally). The pod continues to run and is reachable from inside the cluster.

---

## C. Updating the `cloudflared` Version

The `cloudflared` image is pinned to a specific version in `k8s/cloudflared/deployment.yaml` to prevent unexpected breaking changes from automatic upgrades.

```yaml
image: cloudflare/cloudflared:2025.4.0   # currently pinned
```

Check for new releases at [https://github.com/cloudflare/cloudflared/releases](https://github.com/cloudflare/cloudflared/releases).

To upgrade:

```bash
# 1. Update the image tag in k8s/cloudflared/deployment.yaml
#    e.g. cloudflare/cloudflared:2025.5.0

# 2. Apply the updated manifest — triggers a rolling update
kubectl apply -f k8s/cloudflared/deployment.yaml

# 3. Watch the rollout — old pods are replaced one at a time
kubectl rollout status deployment/cloudflared -n production
# Expected: "successfully rolled out"

# 4. Confirm the new version is running
kubectl get pods -l app=cloudflared -n production -o jsonpath='{.items[0].spec.containers[0].image}'
# Expected: cloudflare/cloudflared:2025.5.0
```

> [!TIP]
> With `replicas: 2` and `topologySpreadConstraints` spreading pods across nodes, there is always one live replica connected to Cloudflare during the rolling update. Tunnel availability is uninterrupted.

---

## D. Rotating the Tunnel Token

The `cloudflared` Tunnel token is a **long-lived, non-expiring credential**. It ties the `cloudflared` pods to your specific Cloudflare account and tunnel UUID.

Because it does not naturally expire, there is no need for automated renewal or routine cron jobs to refresh it. **You only need to rotate the token if you suspect it has been compromised** (e.g., leaked into public source control).

> [!NOTE]
> **Can this be automated?** Yes, but it requires moving the Tunnel definition from the Cloudflare Dashboard clicks into Infrastructure as Code. You can use the [Cloudflare Terraform Provider](https://registry.terraform.io/providers/cloudflare/cloudflare/latest/docs/resources/zero_trust_tunnel_cloudflared) (`cloudflare_zero_trust_tunnel_cloudflared`) to create the tunnel and automatically output the `tunnel_token` as a Kubernetes secret, bypassing the dashboard entirely. Currently, this repo manages the tunnel manually on the Cloudflare side.

### D1. Generate a new token in Cloudflare

1. Go to **Zero Trust → Networks → Tunnels → `production-gke-tunnel`**
2. Click **Configure → Connectors**
3. Click **Revoke** on the current token, then **Generate new token**
4. Copy the new token value

### D2. Update the Kubernetes Secret

```bash
# Delete the existing secret
kubectl delete secret cloudflared-tunnel-token -n production

# Recreate with the new token value
kubectl create secret generic cloudflared-tunnel-token \
  --from-literal=token=<NEW_TOKEN_VALUE> \
  --namespace=production
```

### D3. Update `.env.local`

```bash
# .env.local
TUNNEL_TOKEN=<NEW_TOKEN_VALUE>
```

### D4. Force a pod restart to pick up the new secret

```bash
kubectl rollout restart deployment/cloudflared -n production
kubectl rollout status deployment/cloudflared -n production
# Expected: "successfully rolled out"

# Verify the pods reconnected to Cloudflare
kubectl logs -l app=cloudflared -n production --tail=20
# Expected: "Registered tunnel connection" lines
```

> [!CAUTION]
> There is a brief gap (~30 seconds) between when you delete the old secret and when the new pods with the new token come up. During this window, if the old pods crash-restart, they will fail to authenticate. Keep the rotation quick.

---

## E. Verifying the Tunnel is Healthy

Run these checks in order when routing appears broken.

```bash
# 1. Are the cloudflared pods running?
kubectl get pods -l app=cloudflared -n production
# Expected: 2/2 Running, 0 Restarts

# 2. Are the pods connected to Cloudflare?
kubectl logs -l app=cloudflared -n production --tail=30
# Expected lines:
#   INF Registered tunnel connection connIndex=0 ...
#   INF Registered tunnel connection connIndex=1 ...
# Bad signs: "failed to authenticate", "dial tcp: connection refused"

# 3. Is the tunnel token secret present?
kubectl get secret cloudflared-tunnel-token -n production
# Expected: TYPE=Opaque, DATA=1

# 4. Is the downstream service actually running and ready?
kubectl get pods -l app=<service> -n production
# Expected: 1/1 Running

# 5. Is the service's readinessProbe passing?
kubectl describe pod -l app=<service> -n production | grep -A5 "Readiness"

# 6. Can cloudflared reach the service internally? (exec into a cloudflared pod)
kubectl exec -it \
  $(kubectl get pod -l app=cloudflared -n production -o jsonpath='{.items[0].metadata.name}') \
  -n production -- \
  wget -qO- http://<service>.production.svc.cluster.local:<PORT>/healthz
# Expected: healthy response from the service
```

**Common failure modes:**

| Symptom | Likely cause | Fix |
|---|---|---|
| `kubectl logs` shows `failed to authenticate` | Tunnel token is wrong or expired | Rotate the token (Section D) |
| `kubectl logs` shows `dial tcp: lookup api.cloudflare.com` | GKE nodes have no internet access | Check Cloud NAT (see network-management.md) |
| Cloudflare dashboard shows tunnel as Inactive | Both `cloudflared` pods are down or disconnected | Check pod status, check token secret |
| Public URL returns Cloudflare 1033 error | Tunnel is Healthy in dashboard but can't reach the backend | Check the Public Hostname URL is correct, verify service ClusterIP |
| Public URL returns Cloudflare 502/503 | `cloudflared` can reach the pod but the pod is crashing | Check pod logs and readinessProbe |

---

## Quick Reference

```bash
# ── cloudflared pods ────────────────────────────────────────────────────────────

# Check pod status
kubectl get pods -l app=cloudflared -n production

# Stream logs from all cloudflared pods
kubectl logs -l app=cloudflared -n production -f

# Restart cloudflared (e.g. after token rotation)
kubectl rollout restart deployment/cloudflared -n production

# ── Services ────────────────────────────────────────────────────────────────────

# List all ClusterIP services in production namespace
kubectl get svc -n production

# Verify service has the correct selector labels
kubectl describe svc <service> -n production

# ── Cloudflare (dashboard actions — no CLI) ─────────────────────────────────────

# Add/edit/delete routes:      Zero Trust → Networks → Tunnels → production-gke-tunnel → Edit → Public Hostnames
# Check tunnel health:          Zero Trust → Networks → Tunnels → production-gke-tunnel → Status
# Check active connectors:      Zero Trust → Networks → Tunnels → production-gke-tunnel → Connectors tab
# Generate a new tunnel token:  Zero Trust → Networks → Tunnels → production-gke-tunnel → Configure → Connectors
```
