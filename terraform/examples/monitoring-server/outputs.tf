output "instance_id" {
  description = "ID of the monitoring server instance, absent when the instance is not enabled."
  value       = module.monitoring_server.instance_id
}

output "private_ip" {
  description = "Private IP address of the server, which survives an instance replacement."
  value       = module.monitoring_server.private_ip
}

output "grafana_url" {
  description = "URL of the Grafana UI."
  value       = module.monitoring_server.grafana_url
}

output "remote_write_url" {
  description = "URL to which the nodes push metrics with Prometheus remote write."
  value       = module.monitoring_server.remote_write_url
}

output "loki_push_url" {
  description = "URL to which the nodes push logs with the Loki push API."
  value       = module.monitoring_server.loki_push_url
}

output "security_group_id" {
  description = "ID of the security group of the server."
  value       = module.monitoring_server.security_group_id
}

output "ingest_client_security_group_id" {
  description = "ID of the security group to attach to every node that pushes metrics and logs."
  value       = module.monitoring_server.ingest_client_security_group_id
}

output "admin_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the Grafana admin password after the first boot."
  value       = module.monitoring_server.admin_secret_arn
}

output "tls_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the server's own CA, or the certificate that the operator puts there."
  value       = module.monitoring_server.tls_secret_arn
}

output "push_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the push token and the CA certificate, for the settings of every node that pushes."
  value       = module.monitoring_server.push_secret_arn
}

output "push_policy_arn" {
  description = "ARN of the IAM policy to attach to the role of every node that pushes. It allows reading the push secret."
  value       = module.monitoring_server.push_policy_arn
}

output "ingest" {
  description = "All that a cluster needs to push, in one object: where to push, the two security groups, the push secret and the policy to read it."
  value       = module.monitoring_server.ingest
}

output "data_volume_id" {
  description = "ID of the volume with Grafana's database and the newest metrics and logs."
  value       = module.monitoring_server.data_volume_id
}

output "bucket_name" {
  description = "Name of the S3 bucket for metrics and logs, created or passed in."
  value       = module.monitoring_server.bucket_name
}

output "iam_role_name" {
  description = "Name of the IAM role of the server."
  value       = module.monitoring_server.iam_role_name
}
