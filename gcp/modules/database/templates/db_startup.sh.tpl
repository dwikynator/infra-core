#!/usr/bin/env bash
set -euo pipefail

# ── Variables injected by Terraform templatefile() ───────────────────────────
NODE_NAME="${node_name}"
NODE1_IP="${node1_ip}"
NODE2_IP="${node2_ip}"
NODE3_IP="${node3_ip}"
MY_IP=$(curl -s "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/ip" -H "Metadata-Flavor: Google")
CLUSTER_NAME="${cluster_name}"
PG_ADMIN_PASSWORD="${pg_admin_password}"
PG_REPLICATION_PASSWORD="${pg_replication_password}"

# postgresql-16 is NOT in Ubuntu 22.04 default repos — must add PGDG first
apt-get install -y gnupg curl lsb-release
curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
  | gpg --dearmor -o /etc/apt/trusted.gpg.d/postgresql.gpg
echo "deb http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
  > /etc/apt/sources.list.d/pgdg.list

# ── Install dependencies ──────────────────────────────────────────────────────
apt-get update -y
apt-get install -y postgresql-16 python3-pip python3-venv haproxy
pip3 install patroni[etcd3] psycopg2-binary

# ── Download and install official etcd binary ────────────────────────────────
ETCD_VER="v3.5.13"
DOWNLOAD_URL="https://storage.googleapis.com/etcd"
curl -L $${DOWNLOAD_URL}/$${ETCD_VER}/etcd-$${ETCD_VER}-linux-amd64.tar.gz -o /tmp/etcd.tar.gz
mkdir -p /tmp/etcd-download
tar xzvf /tmp/etcd.tar.gz -C /tmp/etcd-download --strip-components=1
mv /tmp/etcd-download/etcd /usr/local/bin/
mv /tmp/etcd-download/etcdctl /usr/local/bin/
rm -rf /tmp/etcd.tar.gz /tmp/etcd-download

# Create etcd user
useradd -r -M -s /sbin/nologin etcd

# ── Risk C: Mount dedicated etcd SSD disk ────────────────────────────────────
# The disk is attached as 'etcd-disk'. Find it by its GCP device name.
ETCD_DEV="/dev/disk/by-id/google-etcd-disk"
mkfs.ext4 -F "$ETCD_DEV"
mkdir -p /var/lib/etcd
mount "$ETCD_DEV" /var/lib/etcd
chown etcd:etcd /var/lib/etcd
# Persist mount across reboots
echo "$ETCD_DEV /var/lib/etcd ext4 defaults,nofail 0 2" >> /etc/fstab

# ── Mount Postgres data disk ──────────────────────────────────────────────────
PG_DEV="/dev/disk/by-id/google-postgres-disk"
mkfs.ext4 -F "$PG_DEV"
mkdir -p /var/lib/postgresql/data
mount "$PG_DEV" /var/lib/postgresql/data
chown -R postgres:postgres /var/lib/postgresql/data
echo "$PG_DEV /var/lib/postgresql/data ext4 defaults,nofail 0 2" >> /etc/fstab

# Ubuntu auto-starts a default postgres cluster which clashes with Patroni on port 5432.
# We must stop and disable the default postgres service.
systemctl stop postgresql
systemctl disable postgresql

# ── Risk B: Bootstrap state detection ────────────────────────────────────────
# If etcd already has a 'member' directory, this node has been part of a cluster
# before. Set state to 'existing' so it rejoins rather than trying to form a new
# cluster (which would cause split-brain if the other 2 nodes are still running).
if [ -d "/var/lib/etcd/member" ]; then
  CLUSTER_STATE="existing"
else
  CLUSTER_STATE="new"
fi

# ── Write etcd configuration ──────────────────────────────────────────────────
mkdir -p /etc/etcd
cat > /etc/etcd/etcd.conf.yml <<EOF
name: $NODE_NAME
data-dir: /var/lib/etcd/data
listen-client-urls: http://0.0.0.0:2379
advertise-client-urls: http://$MY_IP:2379
listen-peer-urls: http://0.0.0.0:2380
initial-advertise-peer-urls: http://$MY_IP:2380
initial-cluster: node-1=http://$NODE1_IP:2380,node-2=http://$NODE2_IP:2380,node-3=http://$NODE3_IP:2380
initial-cluster-state: $CLUSTER_STATE
initial-cluster-token: $CLUSTER_NAME-etcd
EOF

chown -R etcd:etcd /etc/etcd
chown -R etcd:etcd /var/lib/etcd

# Create clean systemd service file
cat > /etc/systemd/system/etcd.service <<EOF
[Unit]
Description=etcd Key-Value Store
Documentation=https://github.com/etcd-io/etcd
After=network.target

[Service]
User=etcd
Type=notify
ExecStart=/usr/local/bin/etcd --config-file /etc/etcd/etcd.conf.yml
Restart=always
RestartSec=5s
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable etcd
systemctl start etcd

# ── Risk B: Wait for etcd quorum before starting Patroni ─────────────────────
# Patroni MUST NOT start until etcd has a quorum of 2/3 nodes.
# This loop blocks until all 3 etcd endpoints are reachable.
until ETCDCTL_API=3 etcdctl endpoint health \
  --endpoints="http://$NODE1_IP:2379,http://$NODE2_IP:2379,http://$NODE3_IP:2379"; do
  echo "[$(date)] Waiting for etcd quorum..."
  sleep 5
done
echo "[$(date)] etcd quorum established. Starting Patroni."

# ── Write Patroni configuration ───────────────────────────────────────────────
mkdir -p /etc/patroni
cat > /etc/patroni/patroni.yml <<EOF
scope: $CLUSTER_NAME
namespace: /db/
name: $NODE_NAME

restapi:
  listen: 0.0.0.0:8008
  connect_address: $MY_IP:8008

etcd3:
  hosts: $NODE1_IP:2379,$NODE2_IP:2379,$NODE3_IP:2379

bootstrap:
  dcs:
    ttl: 30
    loop_wait: 10
    retry_timeout: 10
    maximum_lag_on_failover: 1048576
    postgresql:
      use_pg_rewind: true
      parameters:
        max_connections: 100
        wal_level: replica
        hot_standby: "on"
        wal_log_hints: "on"
  initdb:
    - encoding: UTF8
    - data-checksums
  pg_hba:
    - host replication replicator 0.0.0.0/0 md5
    - host all all 10.0.0.0/8 md5

postgresql:
  listen: 0.0.0.0:5432
  connect_address: $MY_IP:5432
  data_dir: /var/lib/postgresql/data/main
  bin_dir: /usr/lib/postgresql/16/bin
  pgpass: /tmp/pgpass
  authentication:
    replication:
      username: replicator
      password: $PG_REPLICATION_PASSWORD
    superuser:
      username: postgres
      password: $PG_ADMIN_PASSWORD
  parameters:
    unix_socket_directories: '/var/run/postgresql'

tags:
  nofailover: false
  noloadbalance: false
  clonefrom: false
EOF

# ── Create Patroni systemd service ────────────────────────────────────────────
cat > /etc/systemd/system/patroni.service <<EOF
[Unit]
Description=Patroni — HA Postgres cluster manager
After=network.target etcd.service

[Service]
User=postgres
ExecStart=/usr/local/bin/patroni /etc/patroni/patroni.yml
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable patroni
systemctl start patroni
