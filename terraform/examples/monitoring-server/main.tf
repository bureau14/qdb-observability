module "monitoring_server" {
  source = "../../modules/monitoring-server"

  name = var.name
  tags = var.tags

  ami_id           = var.ami_id
  instance_type    = var.instance_type
  instance_enabled = var.instance_enabled

  vpc_id     = var.vpc_id
  subnet_id  = var.subnet_id
  private_ip = var.private_ip

  root_volume_size_gb    = var.root_volume_size_gb
  data_volume_size_gb    = var.data_volume_size_gb
  metrics_retention_days = var.metrics_retention_days
  logs_retention_days    = var.logs_retention_days

  ui_ingress_cidr               = var.ui_ingress_cidr
  ui_ingress_prefix_list_id     = var.ui_ingress_prefix_list_id
  ui_ingress_security_group_id  = var.ui_ingress_security_group_id
  ingest_ingress_cidr           = var.ingest_ingress_cidr
  ingest_ingress_prefix_list_id = var.ingest_ingress_prefix_list_id

  alert_sns_topic_arn = var.alert_sns_topic_arn
}
