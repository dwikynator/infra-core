output "node_ips" {
  description = "Map of node name to static internal IP"
  value = {
    for k, v in google_compute_address.db : k => v.address
  }
}

output "node1_ip" { value = google_compute_address.db["node-1"].address }
output "node2_ip" { value = google_compute_address.db["node-2"].address }
output "node3_ip" { value = google_compute_address.db["node-3"].address }
