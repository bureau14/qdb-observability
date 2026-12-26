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

# The fixture does not use the last two. They are for a cluster that has
# security group rules of its own, and are named here because OpenTofu warns
# about a value that the type does not name.
variable "ingest" {
  type = object({
    remote_write_url                = string
    loki_push_url                   = string
    ingest_client_security_group_id = string
    push_secret_arn                 = string
    push_policy_arn                 = string
    server_address                  = optional(string)
    security_group_id               = optional(string)
  })
  description = "Where and how to push: the ingest output of the monitoring server."

  # The nodes send the token to both URLs, so both must be of one server.
  validation {
    condition = (
      can(regex("^https://[a-zA-Z0-9.-]+:8443/api/v1/push$", var.ingest.remote_write_url)) &&
      try(var.ingest.loki_push_url == replace(var.ingest.remote_write_url, ":8443/", ":8443/loki/"), false)
    )
    error_message = "The remote_write_url and the loki_push_url in ingest must be https://<host>:8443/api/v1/push and https://<host>:8443/loki/api/v1/push, with the same host."
  }

  validation {
    condition     = can(regex("^sg-[0-9a-f]+$", var.ingest.ingest_client_security_group_id))
    error_message = "The ingest_client_security_group_id in ingest must be the ID of a security group, sg- and hexadecimal digits."
  }

  validation {
    condition     = can(regex("^arn:[a-z0-9-]+:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", var.ingest.push_secret_arn))
    error_message = "The push_secret_arn in ingest must be the ARN of a Secrets Manager secret."
  }

  validation {
    condition     = can(regex("^arn:[a-z0-9-]+:iam::[0-9]{12}:policy/.+$", var.ingest.push_policy_arn))
    error_message = "The push_policy_arn in ingest must be the ARN of an IAM policy."
  }
}
