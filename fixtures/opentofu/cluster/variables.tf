variable "region" {
  type        = string
  description = "AWS region to deploy into."
}

variable "name" {
  type        = string
  description = "Prefix of every Name tag, and the cluster label of the metrics and logs."
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "Tags for every resource, in addition to Name."
}

variable "vpc_id" {
  type        = string
  description = "ID of the VPC of the fixture."
}

variable "subnet_id" {
  type        = string
  description = "ID of the private subnet of every fixture instance."
}

variable "qdbd_ami_id" {
  type        = string
  description = "ID of an image built from fixtures/packer/qdbd."
}

variable "rest_ami_id" {
  type        = string
  description = "ID of an image built from fixtures/packer/qdb-rest."
}

variable "node_count" {
  type        = number
  default     = 2
  description = "Number of qdbd nodes. The community edition of QuasarDB allows two."
}

variable "instance_type" {
  type        = string
  default     = "t4g.small"
  description = "Instance type of every fixture instance."
}

variable "monitoring_server_address" {
  type        = string
  description = "Private IP address of the monitoring server, its private_ip output."
}

variable "ingest_client_security_group_id" {
  type        = string
  description = "ID of the security group whose members may push to the monitoring server, its ingest_client_security_group_id output."
}
