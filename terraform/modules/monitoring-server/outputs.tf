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
  value       = "http://${aws_network_interface.server.private_ip}:3000"
}

output "remote_write_url" {
  description = "URL to which the nodes push metrics with Prometheus remote write."
  value       = "http://${aws_network_interface.server.private_ip}:9090/api/v1/write"
}

output "loki_push_url" {
  description = "URL to which the nodes push logs with the Loki push API."
  value       = "http://${aws_network_interface.server.private_ip}:3100/loki/api/v1/push"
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

output "data_volume_id" {
  description = "ID of the volume that stores the metrics and logs."
  value       = aws_ebs_volume.data.id
}

output "iam_role_name" {
  description = "Name of the IAM role of the server."
  value       = aws_iam_role.server.name
}
