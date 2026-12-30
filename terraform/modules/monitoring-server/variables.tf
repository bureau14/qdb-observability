# Optional strings use "" for "not given", because CloudFormation parameters
# have no null and the two implementations take the same inputs. They are not
# nullable, so a caller that passes null gets the default.

## Identity

variable "name" {
  description = "Name of this monitoring server. It prefixes every Name tag and is the name the server reports about itself. Do not change it after the first apply: a new name replaces the security groups, the secrets, the push policy and the IAM role, and the apply fails at a bucket that the deployment created and that holds objects, after it deleted most settings of that bucket."
  type        = string
  default     = "qdb-observability"
  nullable    = false

  # The CloudFormation template uses the stack name here, so the rules are
  # those of a stack name.
  validation {
    condition     = can(regex("^[a-zA-Z][-a-zA-Z0-9]{0,127}$", var.name))
    error_message = "The name must start with a letter and hold at most 128 letters, digits and hyphens."
  }
}

variable "tags" {
  description = "Tags to put on every taggable resource. The module sets the Name tag itself and ignores one given here. Tags are readable by everyone who can describe the resources, so never put a secret in one."
  type        = map(string)
  default     = {}
  nullable    = false

  # AWS allows 50 tags on a resource, and Name is one of them.
  validation {
    condition     = length(var.tags) <= 49
    error_message = "At most 49 tags are possible: AWS allows 50 on a resource, and the module adds Name."
  }

  validation {
    condition     = alltrue([for k, v in var.tags : length(k) >= 1 && length(k) <= 128 && length(v) <= 256 && !startswith(lower(k), "aws:")])
    error_message = "A tag key must have 1 to 128 characters and not start with aws:, and a tag value at most 256 characters."
  }
}

## Instance

variable "ami_ssm_parameter_name" {
  description = "Name of the SSM parameter that holds the ID of the monitoring server AMI. The default is the one that build.sh writes, so an apply after a build replaces the instance. It is not read when ami_id is set. Do not put a depends_on on the module call: it can defer the lookup to the apply, and the instance is then replaced although the AMI is the same."
  type        = string
  default     = "/qdb/observability/server/ami-id"
  nullable    = false

  validation {
    condition     = can(regex("^[a-zA-Z0-9_./:-]+$", var.ami_ssm_parameter_name))
    error_message = "The SSM parameter name must not be empty and can hold letters, digits and the characters _ . / : and hyphen."
  }
}

variable "ami_id" {
  description = "ID of a monitoring server AMI built from this repository, to use that one and not the last one built. Leave empty to take the ID from ami_ssm_parameter_name. It must be known at plan time."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^(ami-([0-9a-f]{8}|[0-9a-f]{17}))?$", var.ami_id))
    error_message = "The AMI ID must be empty or look like ami- followed by 8 or 17 hexadecimal digits."
  }
}

variable "instance_type" {
  description = "EC2 instance type of the monitoring server. Its architecture must match that of the AMI."
  type        = string
  default     = "t4g.medium"
  nullable    = false
}

variable "instance_enabled" {
  description = "Whether the instance and its volume attachment exist. When false, everything else stays: data volume, bucket, network interface, secrets, security groups, push policy and IAM role."
  type        = bool
  default     = true
  nullable    = false
}

## Network

variable "vpc_id" {
  description = "ID of the existing VPC in which the security groups are created."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "The VPC ID must look like vpc- followed by hexadecimal digits."
  }
}

variable "subnet_id" {
  description = "ID of the existing private subnet of the server. It needs a route to the AWS APIs, through a NAT gateway or VPC endpoints. A subnet that assigns public IPv4 addresses is refused, and so is a later move to another availability zone: the data volume cannot follow."
  type        = string

  validation {
    condition     = can(regex("^subnet-[0-9a-f]+$", var.subnet_id))
    error_message = "The subnet ID must look like subnet- followed by hexadecimal digits."
  }
}

variable "private_ip" {
  description = "Private IPv4 address of the server inside the subnet. Leave empty to let AWS choose one. A later change to another address replaces the network interface and the instance."
  type        = string
  default     = ""
  nullable    = false

  # cidrnetmask accepts IPv4 only. The comparison rejects leading zeros, which
  # the CloudFormation pattern rejects too.
  validation {
    condition     = var.private_ip == "" || try(cidrnetmask("${var.private_ip}/32") != "" && cidrhost("${var.private_ip}/32", 0) == var.private_ip, false)
    error_message = "The private IP must be empty or an IPv4 address such as 10.0.1.10."
  }
}

variable "dns_name" {
  description = "DNS name that people and nodes use for the server instead of its address. It goes into every URL and into the certificate. Creating the record is up to you. Needed with a certificate of your own. Set it before the first cluster pushes: nodes keep the URL that they were deployed with."
  type        = string
  default     = ""
  nullable    = false

  # The last label starts with a letter, which tells a name from an address.
  validation {
    condition     = length(var.dns_name) <= 253 && can(regex("^(([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\\.)*[a-zA-Z]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)?$", var.dns_name))
    error_message = "The DNS name must be empty or a name such as monitoring.example.com, without a scheme, a port or a dot at the end."
  }
}

## Storage and retention

variable "root_volume_size_gb" {
  description = "Size of the root volume in GiB. It cannot be smaller than the root snapshot of the AMI."
  type        = number
  default     = 16
  nullable    = false

  validation {
    condition     = var.root_volume_size_gb >= 1 && var.root_volume_size_gb <= 65536 && floor(var.root_volume_size_gb) == var.root_volume_size_gb
    error_message = "The root volume size must be a whole number from 1 to 65536, the limits of gp3."
  }
}

variable "data_volume_size_gb" {
  description = "Size in GiB of the data volume. It holds Grafana's database and the newest metrics and logs. It can grow later, but not shrink."
  type        = number
  default     = 20
  nullable    = false

  validation {
    condition     = var.data_volume_size_gb >= 1 && var.data_volume_size_gb <= 65536 && floor(var.data_volume_size_gb) == var.data_volume_size_gb
    error_message = "The data volume size must be a whole number from 1 to 65536, the limits of gp3."
  }
}

# The defaults of the next two are what every gp3 volume has without extra
# cost.

variable "data_volume_iops" {
  description = "Provisioned IOPS of the data volume, from 3000 to 80000. AWS allows at most 500 per GiB of its size."
  type        = number
  default     = 3000
  nullable    = false

  validation {
    condition     = var.data_volume_iops >= 3000 && var.data_volume_iops <= 80000 && floor(var.data_volume_iops) == var.data_volume_iops
    error_message = "The data volume IOPS must be a whole number from 3000 to 80000, the limits of gp3."
  }
}

variable "data_volume_throughput_mibps" {
  description = "Provisioned throughput of the data volume in MiB/s, from 125 to 2000. AWS allows at most 0.25 per provisioned IOPS. Some releases of the AWS provider refuse more than 1000."
  type        = number
  default     = 125
  nullable    = false

  validation {
    condition     = var.data_volume_throughput_mibps >= 125 && var.data_volume_throughput_mibps <= 2000 && floor(var.data_volume_throughput_mibps) == var.data_volume_throughput_mibps
    error_message = "The data volume throughput must be a whole number from 125 to 2000, the limits of gp3."
  }
}

variable "bucket_name" {
  description = "Name of an existing S3 bucket for metrics and logs, in the account and region of the server. No other running monitoring server may use it: two would show and delete each other's data. The deployment changes no setting of it. Leave empty to have a bucket created. The value must be known at plan time."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])?$", var.bucket_name))
    error_message = "The bucket name must be empty or the name of an S3 bucket, not its ARN or URL: 3 to 63 lowercase letters, digits, hyphens and dots."
  }
}

variable "metrics_retention_days" {
  description = "Number of days the server keeps metrics, from 1 to 3650."
  type        = number
  default     = 30
  nullable    = false

  validation {
    condition     = var.metrics_retention_days >= 1 && var.metrics_retention_days <= 3650 && floor(var.metrics_retention_days) == var.metrics_retention_days
    error_message = "The metrics retention must be a whole number of days from 1 to 3650."
  }
}

variable "logs_retention_days" {
  description = "Number of days the server keeps logs, from 1 to 3650."
  type        = number
  default     = 30
  nullable    = false

  validation {
    condition     = var.logs_retention_days >= 1 && var.logs_retention_days <= 3650 && floor(var.logs_retention_days) == var.logs_retention_days
    error_message = "The logs retention must be a whole number of days from 1 to 3650."
  }
}

## Access

variable "ui_ingress_cidr" {
  description = "IPv4 CIDR that may open the Grafana UI. Leave empty for no CIDR rule; pass a managed prefix list for several CIDRs."
  type        = string
  default     = ""
  nullable    = false

  # The provider refuses a CIDR with host bits, such as 10.0.1.5/16, but its
  # message names a resource and not this variable. cidrnetmask accepts IPv4
  # only.
  validation {
    condition     = var.ui_ingress_cidr == "" || try(cidrnetmask(var.ui_ingress_cidr) != "" && cidrsubnet(var.ui_ingress_cidr, 0, 0) == var.ui_ingress_cidr, false)
    error_message = "The UI ingress CIDR must be empty or an IPv4 CIDR without host bits, such as 10.0.0.0/16."
  }
}

variable "ui_ingress_prefix_list_id" {
  description = "ID of a managed prefix list that may open the Grafana UI. Leave empty for no prefix list rule. The value must be known at plan time."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^(pl-[0-9a-f]+)?$", var.ui_ingress_prefix_list_id))
    error_message = "The UI ingress prefix list ID must be empty or look like pl- followed by hexadecimal digits."
  }
}

variable "ui_ingress_security_group_id" {
  description = "ID of a security group whose members may open the Grafana UI. Leave empty for no security group rule. The value must be known at plan time."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^(sg-[0-9a-f]+)?$", var.ui_ingress_security_group_id))
    error_message = "The UI ingress security group ID must be empty or look like sg- followed by hexadecimal digits."
  }
}

variable "ingest_ingress_cidr" {
  description = "IPv4 CIDR that may push metrics and logs, in addition to members of the ingest clients security group. Leave empty for no CIDR rule. A push also needs the token of the push secret."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = var.ingest_ingress_cidr == "" || try(cidrnetmask(var.ingest_ingress_cidr) != "" && cidrsubnet(var.ingest_ingress_cidr, 0, 0) == var.ingest_ingress_cidr, false)
    error_message = "The ingest ingress CIDR must be empty or an IPv4 CIDR without host bits, such as 10.0.0.0/16."
  }
}

variable "ingest_ingress_prefix_list_id" {
  description = "ID of a managed prefix list that may push metrics and logs, in addition to members of the ingest clients security group. Leave empty for no prefix list rule. A push also needs the token of the push secret. The value must be known at plan time."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^(pl-[0-9a-f]+)?$", var.ingest_ingress_prefix_list_id))
    error_message = "The ingest ingress prefix list ID must be empty or look like pl- followed by hexadecimal digits."
  }
}

## Encryption and permissions

variable "kms_key_arn" {
  description = "ARN of a customer managed KMS key that encrypts the data volume, the root volume, the secrets and the bucket that the deployment creates. Leave empty for the default keys of the account. Decide before the first apply: the data volume cannot change its key. The key policy must allow the server role, the roles of the nodes and whoever deploys to use the key."
  type        = string
  default     = ""
  nullable    = false

  # An alias is refused, because AWS reports the key behind it and every plan
  # would then show a difference.
  validation {
    condition     = can(regex("^(arn:[a-z0-9-]+:kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+)?$", var.kms_key_arn))
    error_message = "The KMS key must be empty or a key ARN, not an alias, such as arn:aws:kms:us-east-1:111122223333:key/example."
  }
}

variable "permissions_boundary_arn" {
  description = "ARN of an IAM policy to set as the permissions boundary of the server role. Leave empty for none. The boundary must allow what the role needs."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = can(regex("^(arn:[a-z0-9-]+:iam::([0-9]{12}|aws):policy/[A-Za-z0-9+=,.@_/-]+)?$", var.permissions_boundary_arn))
    error_message = "The permissions boundary must be empty or an IAM policy ARN such as arn:aws:iam::111122223333:policy/example."
  }
}

## Alerts

variable "alert_sns_topic_arn" {
  description = "ARN of the standard SNS topic that receives alerts. A FIFO topic is refused: it drops a recovery that follows its alert within five minutes. Leave empty to publish no alerts. If the topic is encrypted with a customer managed KMS key, the key policy must allow the server role to use the key."
  type        = string
  default     = ""
  nullable    = false

  # SNS allows a dot in a topic name only in the .fifo suffix, so the pattern
  # without a dot refuses FIFO topics.
  validation {
    condition     = can(regex("^(arn:[a-z0-9-]+:sns:[a-z0-9-]+:[0-9]{12}:[A-Za-z0-9_-]{1,256})?$", var.alert_sns_topic_arn))
    error_message = "The alert topic must be empty or the ARN of a standard SNS topic, not a FIFO topic, such as arn:aws:sns:us-east-1:111122223333:example."
  }
}
