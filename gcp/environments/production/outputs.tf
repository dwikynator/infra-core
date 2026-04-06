output "node1_ip" {
  description = "Static internal IP of Patroni node-1"
  value       = module.database.node1_ip
}
output "node2_ip" {
  description = "Static internal IP of Patroni node-2"
  value       = module.database.node2_ip
}
output "node3_ip" {
  description = "Static internal IP of Patroni node-3"
  value       = module.database.node3_ip
}
