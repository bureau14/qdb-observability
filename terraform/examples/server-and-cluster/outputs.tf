# The first five have the names that the commands in the README read.

output "instance_id" {
  description = "ID of the monitoring server instance, absent when the instance is not enabled."
  value       = module.monitoring_server.instance_id
}

output "grafana_url" {
  description = "URL of the Grafana UI."
  value       = module.monitoring_server.grafana_url
}

output "admin_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the Grafana admin password after the first boot."
  value       = module.monitoring_server.admin_secret_arn
}

output "push_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the push token and the CA certificate."
  value       = module.monitoring_server.push_secret_arn
}

output "bucket_name" {
  description = "Name of the S3 bucket for metrics and logs. Empty it before the destroy."
  value       = module.monitoring_server.bucket_name
}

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
