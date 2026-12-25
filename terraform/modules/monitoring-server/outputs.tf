output "instance_id" {
  description = "ID of the monitoring server instance, absent when the instance is not enabled."
  value       = one(aws_instance.server[*].id)
}

output "private_ip" {
  description = "Private IP address of the server, which survives an instance replacement."
  value       = aws_network_interface.server.private_ip
}

output "grafana_url" {
  description = "URL of the Grafana UI."
  value       = "https://${local.server_host}"
}

output "remote_write_url" {
  description = "URL to which the nodes push metrics with Prometheus remote write."
  value       = "https://${local.server_host}:8443/api/v1/push"
}

output "loki_push_url" {
  description = "URL to which the nodes push logs with the Loki push API."
  value       = "https://${local.server_host}:8443/loki/api/v1/push"
}

output "security_group_id" {
  description = "ID of the security group of the server."
  value       = aws_security_group.server.id
}

output "ingest_client_security_group_id" {
  description = "ID of the security group to attach to every node that pushes metrics and logs."
  value       = aws_security_group.ingest_clients.id
}

output "admin_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the Grafana admin password after the first boot."
  value       = aws_secretsmanager_secret.grafana_admin.arn
}

output "tls_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the server's own CA, or the certificate that the operator puts there."
  value       = aws_secretsmanager_secret.tls.arn
}

output "push_secret_arn" {
  description = "ARN of the Secrets Manager secret that holds the push token and the CA certificate, for the settings of every node that pushes."
  value       = aws_secretsmanager_secret.push.arn
}

output "push_policy_arn" {
  description = "ARN of the IAM policy to attach to the role of every node that pushes. It allows reading the push secret."
  value       = aws_iam_policy.push.arn
}

output "ingest" {
  description = "All that a cluster needs to push, in one object: where to push, the two security groups, the push secret and the policy to read it."
  value = {
    server_address                  = local.server_host
    remote_write_url                = "https://${local.server_host}:8443/api/v1/push"
    loki_push_url                   = "https://${local.server_host}:8443/loki/api/v1/push"
    security_group_id               = aws_security_group.server.id
    ingest_client_security_group_id = aws_security_group.ingest_clients.id
    push_secret_arn                 = aws_secretsmanager_secret.push.arn
    push_policy_arn                 = aws_iam_policy.push.arn
  }
}

output "data_volume_id" {
  description = "ID of the volume with Grafana's database and the newest metrics and logs."
  value       = aws_ebs_volume.data.id
}

output "bucket_name" {
  description = "Name of the S3 bucket for metrics and logs, created or passed in."
  value       = local.bucket_name
}

output "iam_role_name" {
  description = "Name of the IAM role of the server."
  value       = aws_iam_role.server.name
}
