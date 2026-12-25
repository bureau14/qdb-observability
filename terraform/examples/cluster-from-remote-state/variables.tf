# The module validates the values.

variable "region" {
  description = "AWS region of the cluster, which must be that of the server."
  type        = string
}

variable "name" {
  description = "Name of the cluster, and the cluster label of its metrics and logs. Each cluster of a server needs its own."
  type        = string
  default     = "qdb-fixture"
}

variable "tags" {
  description = "Tags to put on every taggable resource. Tags are readable by everyone who can describe the resources, so never put a secret in one."
  type        = map(string)
  default     = {}
}

variable "vpc_id" {
  description = "ID of the VPC of the cluster, which must be that of the server: the security group that the nodes carry belongs to it."
  type        = string
}

variable "subnet_id" {
  description = "ID of the existing private subnet of the cluster. It needs a route to the AWS APIs, through a NAT gateway or VPC endpoints."
  type        = string
}

variable "qdbd_ami_id" {
  description = "ID of an image built from fixtures/packer/qdbd."
  type        = string
}

variable "rest_ami_id" {
  description = "ID of an image built from fixtures/packer/qdb-rest."
  type        = string
}
