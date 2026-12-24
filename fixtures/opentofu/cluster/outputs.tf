output "node_instance_ids" {
  description = "IDs of the qdbd node instances, in node order."
  value       = aws_instance.node[*].id
}

output "node_addresses" {
  description = "Private IP addresses of the qdbd nodes, in node order."
  value       = local.node_addresses
}

output "node_hosts" {
  description = "Host labels of the qdbd nodes in metrics and logs, in node order."
  value       = local.node_names
}

output "rest_instance_id" {
  description = "ID of the REST instance."
  value       = aws_instance.rest.id
}

output "rest_address" {
  description = "Private IP address of the REST instance."
  value       = aws_network_interface.rest.private_ip
}

output "cluster_uri" {
  description = "URI of the cluster."
  value       = local.cluster_uri
}
