# These mirror the variables of the module, which validates the values.

variable "region" {
  description = "AWS region in which the monitoring server is deployed."
  type        = string
}

## Identity

variable "name" {
  description = "Name of this monitoring server. It prefixes every Name tag and is the name the server reports about itself. Do not change it after the first apply: a new name replaces the security groups, the secrets, the push policy and the IAM role, and the apply fails at a bucket that the deployment created and that holds objects, after it deleted most settings of that bucket."
  type        = string
  default     = "qdb-observability"
}

variable "tags" {
  description = "Tags to put on every taggable resource. The module sets the Name tag itself and ignores one given here. Tags are readable by everyone who can describe the resources, so never put a secret in one."
  type        = map(string)
  default     = {}
}

## Instance

variable "ami_ssm_parameter_name" {
  description = "Name of the SSM parameter that holds the ID of the monitoring server AMI. The default is the one that build.sh writes, so an apply after a build replaces the instance. It is not read when ami_id is set."
  type        = string
  default     = "/qdb/observability/server/ami-id"
}

variable "ami_id" {
  description = "ID of a monitoring server AMI built from this repository, to use that one and not the last one built. Leave empty to take the ID from ami_ssm_parameter_name."
  type        = string
  default     = ""
}

variable "instance_type" {
  description = "EC2 instance type of the monitoring server. Its architecture must match that of the AMI."
  type        = string
  default     = "t4g.medium"
}

variable "instance_enabled" {
  description = "Whether the instance and its volume attachment exist. When false, everything else stays: data volume, bucket, network interface, secrets, security groups, push policy and IAM role."
  type        = bool
  default     = true
}

## Network

variable "vpc_id" {
  description = "ID of the existing VPC in which the security groups are created."
  type        = string
}

variable "subnet_id" {
  description = "ID of the existing private subnet of the server. It needs a route to the AWS APIs, through a NAT gateway or VPC endpoints. A subnet that assigns public IPv4 addresses is refused, and so is a later move to another availability zone: the data volume cannot follow."
  type        = string
}

variable "private_ip" {
  description = "Private IPv4 address of the server inside the subnet. Leave empty to let AWS choose one. A later change to another address replaces the network interface and the instance."
  type        = string
  default     = ""
}

variable "dns_name" {
  description = "DNS name that people and nodes use for the server instead of its address. It goes into every URL and into the certificate. Creating the record is up to you. Needed with a certificate of your own. Set it before the first cluster pushes: nodes keep the URL that they were deployed with."
  type        = string
  default     = ""
}

## Storage and retention

variable "root_volume_size_gb" {
  description = "Size of the root volume in GiB. It cannot be smaller than the root snapshot of the AMI."
  type        = number
  default     = 16
}

variable "data_volume_size_gb" {
  description = "Size in GiB of the data volume. It holds Grafana's database and the newest metrics and logs. It can grow later, but not shrink."
  type        = number
  default     = 20
}

variable "data_volume_iops" {
  description = "Provisioned IOPS of the data volume, from 3000 to 80000. AWS allows at most 500 per GiB of its size."
  type        = number
  default     = 3000
}

variable "data_volume_throughput_mibps" {
  description = "Provisioned throughput of the data volume in MiB/s, from 125 to 2000. AWS allows at most 0.25 per provisioned IOPS. Some releases of the AWS provider refuse more than 1000."
  type        = number
  default     = 125
}

variable "bucket_name" {
  description = "Name of an existing S3 bucket for metrics and logs, in the account and region of the server. No other running monitoring server may use it: two would show and delete each other's data. The deployment changes no setting of it. Leave empty to have a bucket created."
  type        = string
  default     = ""
}

variable "metrics_retention_days" {
  description = "Number of days the server keeps metrics, from 1 to 3650."
  type        = number
  default     = 30
}

variable "logs_retention_days" {
  description = "Number of days the server keeps logs, from 1 to 3650."
  type        = number
  default     = 30
}

## Access

variable "ui_ingress_cidr" {
  description = "IPv4 CIDR that may open the Grafana UI. Leave empty for no CIDR rule; pass a managed prefix list for several CIDRs."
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

variable "ingest_ingress_cidr" {
  description = "IPv4 CIDR that may push metrics and logs, in addition to members of the ingest clients security group. Leave empty for no CIDR rule. A push also needs the token of the push secret."
  type        = string
  default     = ""
}

variable "ingest_ingress_prefix_list_id" {
  description = "ID of a managed prefix list that may push metrics and logs, in addition to members of the ingest clients security group. Leave empty for no prefix list rule. A push also needs the token of the push secret."
  type        = string
  default     = ""
}

## Encryption and permissions

variable "kms_key_arn" {
  description = "ARN of a customer managed KMS key that encrypts the data volume, the root volume, the secrets and the bucket that the deployment creates. Leave empty for the default keys of the account. Decide before the first apply: the data volume cannot change its key. The key policy must allow the server role, the roles of the nodes and whoever deploys to use the key."
  type        = string
  default     = ""
}

variable "permissions_boundary_arn" {
  description = "ARN of an IAM policy to set as the permissions boundary of the server role. Leave empty for none. The boundary must allow what the role needs."
  type        = string
  default     = ""
}

## Alerts

variable "alert_sns_topic_arn" {
  description = "ARN of the standard SNS topic that receives alerts. A FIFO topic is refused: it drops a recovery that follows its alert within five minutes. Leave empty to publish no alerts. If the topic is encrypted with a customer managed KMS key, the key policy must allow the server role to use the key."
  type        = string
  default     = ""
}
