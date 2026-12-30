output "node_instance_ids" {
  description = "IDs of the qdbd node instances, in node order."
  value       = module.cluster.node_instance_ids
}

output "node_hosts" {
  description = "Host labels of the qdbd nodes in metrics and logs, in node order."
  value       = module.cluster.node_hosts
}

output "rest_instance_id" {
  description = "ID of the REST instance."
  value       = module.cluster.rest_instance_id
}
