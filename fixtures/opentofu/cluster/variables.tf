variable "region" {
  type        = string
  description = "AWS region to deploy into."
}

variable "name" {
  type        = string
  description = "Prefix of every Name tag, and the cluster label of the metrics and logs."

  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9-]{0,62}$", var.name))
    error_message = "The name must start with a letter and have at most 63 letters, digits and hyphens."
  }
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "Tags for every resource, in addition to Name."
}

variable "vpc_id" {
  type        = string
  description = "ID of the VPC of the fixture."

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "The vpc_id must be the ID of a VPC, vpc- and hexadecimal digits."
  }
}

variable "subnet_id" {
  type        = string
  description = "ID of the private subnet of every fixture instance."

  validation {
    condition     = can(regex("^subnet-[0-9a-f]+$", var.subnet_id))
    error_message = "The subnet_id must be the ID of a subnet, subnet- and hexadecimal digits."
  }
}

variable "qdbd_ami_id" {
  type        = string
  description = "ID of an image built from fixtures/packer/qdbd."

  validation {
    condition     = can(regex("^ami-[0-9a-f]+$", var.qdbd_ami_id))
    error_message = "The qdbd_ami_id must be the ID of an image, ami- and hexadecimal digits."
  }
}

variable "rest_ami_id" {
  type        = string
  description = "ID of an image built from fixtures/packer/qdb-rest."

  validation {
    condition     = can(regex("^ami-[0-9a-f]+$", var.rest_ami_id))
    error_message = "The rest_ami_id must be the ID of an image, ami- and hexadecimal digits."
  }
}

variable "node_count" {
  type        = number
  default     = 2
  description = "Number of qdbd nodes, 1 or 2. The community edition of QuasarDB allows two."

  validation {
    condition     = contains([1, 2], var.node_count)
    error_message = "The node_count must be 1 or 2."
  }
}

variable "instance_type" {
  type        = string
  default     = "t4g.small"
  description = "Instance type of every fixture instance. Its architecture must be that of the two images."
}

variable "monitoring_server_address" {
  type        = string
  description = "Address of the monitoring server: its private_ip output, or its dns_name when it has one."

  validation {
    condition     = can(regex("^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$", var.monitoring_server_address))
    error_message = "The monitoring_server_address must be an IPv4 address or a DNS name, without a scheme and a port."
  }
}

variable "push_secret_arn" {
  type        = string
  description = "ARN of the secret with the push token and the CA of the monitoring server, its push_secret_arn output."

  validation {
    condition     = can(regex("^arn:[a-z0-9-]+:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", var.push_secret_arn))
    error_message = "The push_secret_arn must be the ARN of a Secrets Manager secret."
  }
}

variable "push_policy_arn" {
  type        = string
  description = "ARN of the IAM policy that allows reading that secret, the push_policy_arn output of the monitoring server."

  validation {
    condition     = can(regex("^arn:[a-z0-9-]+:iam::[0-9]{12}:policy/.+$", var.push_policy_arn))
    error_message = "The push_policy_arn must be the ARN of an IAM policy."
  }
}

variable "ingest_client_security_group_id" {
  type        = string
  description = "ID of the security group whose members may push to the monitoring server, its ingest_client_security_group_id output."

  validation {
    condition     = can(regex("^sg-[0-9a-f]+$", var.ingest_client_security_group_id))
    error_message = "The ingest_client_security_group_id must be the ID of a security group, sg- and hexadecimal digits."
  }
}
