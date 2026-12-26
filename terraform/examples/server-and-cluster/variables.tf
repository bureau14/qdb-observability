# The two modules validate the values.

variable "region" {
  description = "AWS region of the server and the cluster."
  type        = string
}

variable "tags" {
  description = "Tags to put on every taggable resource. Tags are readable by everyone who can describe the resources, so never put a secret in one."
  type        = map(string)
  default     = {}
}

## Network

variable "vpc_id" {
  description = "ID of the existing VPC of the server and the cluster."
  type        = string
}

variable "subnet_id" {
  description = "ID of the existing private subnet of the server and the cluster. It needs a route to the AWS APIs, through a NAT gateway or VPC endpoints."
  type        = string
}

## Server

variable "server_name" {
  description = "Name of the monitoring server. Do not change it after the first apply."
  type        = string
  default     = "qdb-observability"
}

variable "instance_enabled" {
  description = "Whether the instance of the server exists. Set it to false before a removal, so that the server writes no more into the bucket. Everything else stays."
  type        = bool
  default     = true
}

variable "ui_ingress_cidr" {
  description = "IPv4 CIDR that may open the Grafana UI. Leave empty for no CIDR rule."
  type        = string
  default     = ""
}

variable "ui_ingress_prefix_list_id" {
  description = "ID of a managed prefix list that may open the Grafana UI. Leave empty for no prefix list rule."
  type        = string
  default     = ""
}

variable "ui_ingress_security_group_id" {
  description = "ID of a security group whose members may open the Grafana UI. Leave empty for no security group rule."
  type        = string
  default     = ""
}

## Cluster

variable "cluster_name" {
  description = "Name of the cluster, and the cluster label of its metrics and logs."
  type        = string
  default     = "qdb-fixture"
}

variable "qdbd_ami_id" {
  description = "ID of an image built from fixtures/packer/qdbd."
  type        = string
}

variable "rest_ami_id" {
  description = "ID of an image built from fixtures/packer/qdb-rest."
  type        = string
}
