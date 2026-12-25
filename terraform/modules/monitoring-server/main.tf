# The monitoring server: one instance, its data volume, its bucket, its address
# and its access rules. cloudformation/monitoring-server.yaml creates the same
# resources; a change here belongs there too.

data "aws_partition" "current" {}

data "aws_region" "current" {}

data "aws_caller_identity" "current" {}

data "aws_subnet" "server" {
  id = var.subnet_id
}

# The next three describe what a new instance needs, so they are not read while
# there is to be none. That also keeps the rest manageable after the image is
# gone.

# packer/monitoring-server/build.sh writes this parameter. When the plan fails
# here with "couldn't find resource", no image was recorded under this name in
# this account and region: none was built, or the build could not write the
# parameter. Build one, or set ami_id.
data "aws_ssm_parameter" "server_ami_id" {
  count = var.instance_enabled && var.ami_id == "" ? 1 : 0

  name = var.ami_ssm_parameter_name

  # A name that points at a secret by mistake must not bring its text into the
  # state.
  with_decryption = false

  # The filter of the lookup below takes * and ? as wildcards. A value with one
  # would find an image there, and fail only when the old instance is gone.
  lifecycle {
    postcondition {
      condition     = self.type == "String" && can(regex("^ami-([0-9a-f]{8}|[0-9a-f]{17})$", self.insecure_value))
      error_message = "The SSM parameter ${var.ami_ssm_parameter_name} must have the type String and hold the ID of one AMI, ami- followed by 8 or 17 hexadecimal digits."
    }
  }
}

# An image ID is no secret. The attribute "value" counts as one, and would hide
# the messages of the checks below.
locals {
  ami_id = var.ami_id != "" ? var.ami_id : one(data.aws_ssm_parameter.server_ami_id[*].insecure_value)
}

data "aws_ami" "server" {
  count = var.instance_enabled ? 1 : 0

  include_deprecated = true

  filter {
    name   = "image-id"
    values = [local.ami_id]
  }
}

data "aws_ec2_instance_type" "server" {
  count = var.instance_enabled ? 1 : 0

  instance_type = var.instance_type
}

locals {
  # AWS keeps the first four addresses and the last one of every subnet.
  private_ip_is_usable = var.private_ip == "" ? true : try(
    cidrsubnet("${var.private_ip}/${split("/", data.aws_subnet.server.cidr_block)[1]}", 0, 0) == data.aws_subnet.server.cidr_block
    && !contains([for n in [0, 1, 2, 3, -1] : cidrhost(data.aws_subnet.server.cidr_block, n)], var.private_ip),
    false
  )

  image_root_volume_size_gb = one(flatten([
    for image in data.aws_ami.server : [
      for d in image.block_device_mappings : tonumber(d.ebs["volume_size"]) if d.device_name == image.root_device_name
    ]
  ]))

  # What people and nodes use in a URL.
  server_host = var.dns_name == "" ? aws_network_interface.server.private_ip : var.dns_name

  # The secrets that the server reads and fills.
  server_secret_arns = [
    aws_secretsmanager_secret.grafana_admin.arn,
    aws_secretsmanager_secret.tls.arn,
    aws_secretsmanager_secret.push.arn,
  ]

  # Security group rules have no Name of their own, so the caller's must not
  # end up on them alone.
  rule_tags = { for k, v in var.tags : k => v if k != "Name" }

  # EC2 reserves group names that start with "sg-", and a valid name such as
  # "sg-example" would give one.
  group_name_prefix = startswith("${var.name}-", "sg-") ? "qdb-${var.name}" : var.name

  # IAM allows 38 characters for a role name prefix. AWS appends a unique
  # suffix, so a shortened name cannot collide.
  iam_name_prefix = "${substr(var.name, 0, 30)}-server-"

  # S3 allows 37 characters for a bucket prefix, and lowercase only. AWS appends
  # a unique suffix, so a shortened name cannot collide. S3 reserves the
  # prefixes in the pattern, and a valid name such as "sthree-example" would
  # give one.
  short_bucket_prefix = "${lower(substr(var.name, 0, 30))}-"
  bucket_prefix       = can(regex("^(xn--|sthree-|amzn-s3-demo-)", local.short_bucket_prefix)) ? "qdb-${local.short_bucket_prefix}" : local.short_bucket_prefix

  # The bucket for metrics and logs: the caller's, or else one made here.
  creates_bucket = var.bucket_name == ""
  bucket_name    = local.creates_bucket ? one(aws_s3_bucket.data[*].bucket) : var.bucket_name
  bucket_arn     = "arn:${data.aws_partition.current.partition}:s3:::${local.bucket_name}"

  # The AMI holds all boot logic; these settings are its only input. The text
  # is byte for byte the one that the CloudFormation template renders.
  user_data = <<-EOT
    #cloud-config
    write_files:
      - path: /etc/qdb-observability/server.env
        owner: root:root
        permissions: "0644"
        content: |
          QDB_OBS_NAME=${var.name}
          QDB_OBS_ADMIN_SECRET_ID=${aws_secretsmanager_secret.grafana_admin.arn}
          QDB_OBS_TLS_SECRET_ID=${aws_secretsmanager_secret.tls.arn}
          QDB_OBS_PUSH_SECRET_ID=${aws_secretsmanager_secret.push.arn}
          QDB_OBS_DNS_NAME=${var.dns_name}
          QDB_OBS_BUCKET=${local.bucket_name}
          QDB_OBS_ALERT_SNS_TOPIC_ARN=${var.alert_sns_topic_arn}
          QDB_OBS_METRICS_RETENTION_DAYS=${var.metrics_retention_days}
          QDB_OBS_LOGS_RETENTION_DAYS=${var.logs_retention_days}
  EOT
}

## Security groups

resource "aws_security_group" "server" {
  name_prefix = "${local.group_name_prefix}-server-"
  description = "QuasarDB monitoring server"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.name}-server" })

  # EC2 refuses to delete a group that a network interface still carries. The
  # new group must exist first, so that the interface can move to it.
  lifecycle {
    create_before_destroy = true
  }
}

# Membership opens the way to the push port, and to nothing else. A push also
# needs the token of the push secret, see aws_iam_policy.push.
# Attaching the group to a QuasarDB node opens nothing on that node, and lets
# the node out to that one port of the server. The rules are inline, so that
# Terraform removes any other rule that is added by hand. The server group must
# not have inline rules: they would remove its separate ones.
resource "aws_security_group" "ingest_clients" {
  name_prefix = "${local.group_name_prefix}-ingest-clients-"
  description = "Clients that may push metrics and logs to the QuasarDB monitoring server"
  vpc_id      = var.vpc_id
  ingress     = []

  egress {
    description     = "Ingestion"
    protocol        = "tcp"
    from_port       = 8443
    to_port         = 8443
    security_groups = [aws_security_group.server.id]
  }

  tags = merge(var.tags, { Name = "${var.name}-ingest-clients" })
}

## Security group rules: UI

# Nothing reaches the UI unless the caller names a source.

resource "aws_vpc_security_group_ingress_rule" "ui_cidr" {
  count = var.ui_ingress_cidr == "" ? 0 : 1

  security_group_id = aws_security_group.server.id
  description       = "Grafana UI"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.ui_ingress_cidr

  tags = local.rule_tags
}

resource "aws_vpc_security_group_ingress_rule" "ui_prefix_list" {
  count = var.ui_ingress_prefix_list_id == "" ? 0 : 1

  security_group_id = aws_security_group.server.id
  description       = "Grafana UI"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.ui_ingress_prefix_list_id

  tags = local.rule_tags
}

resource "aws_vpc_security_group_ingress_rule" "ui_security_group" {
  count = var.ui_ingress_security_group_id == "" ? 0 : 1

  security_group_id            = aws_security_group.server.id
  description                  = "Grafana UI"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.ui_ingress_security_group_id

  tags = local.rule_tags
}

## Security group rules: ingestion

# One port takes the pushes of metrics and of logs.

resource "aws_vpc_security_group_ingress_rule" "ingest_clients" {
  security_group_id            = aws_security_group.server.id
  description                  = "Ingestion"
  ip_protocol                  = "tcp"
  from_port                    = 8443
  to_port                      = 8443
  referenced_security_group_id = aws_security_group.ingest_clients.id

  tags = local.rule_tags
}

resource "aws_vpc_security_group_ingress_rule" "ingest_cidr" {
  count = var.ingest_ingress_cidr == "" ? 0 : 1

  security_group_id = aws_security_group.server.id
  description       = "Ingestion"
  ip_protocol       = "tcp"
  from_port         = 8443
  to_port           = 8443
  cidr_ipv4         = var.ingest_ingress_cidr

  tags = local.rule_tags
}

resource "aws_vpc_security_group_ingress_rule" "ingest_prefix_list" {
  count = var.ingest_ingress_prefix_list_id == "" ? 0 : 1

  security_group_id = aws_security_group.server.id
  description       = "Ingestion"
  ip_protocol       = "tcp"
  from_port         = 8443
  to_port           = 8443
  prefix_list_id    = var.ingest_ingress_prefix_list_id

  tags = local.rule_tags
}

## Security group rules: egress

# Secrets Manager, Systems Manager, S3 and SNS all answer over HTTPS and at
# public addresses that are not fixed. The DNS and time services of the VPC
# need no rule: security groups do not filter them.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.server.id
  description       = "HTTPS to the AWS APIs"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"

  tags = local.rule_tags
}

## Secrets

# All three are created without a value. The instance generates the values at
# first boot and writes them here, so none is ever in the state or in
# user-data.
#
# They are deleted at once instead of after the default 30 days, so that a
# destroy leaves nothing behind. The values are worthless without the server,
# and CloudFormation deletes a secret in the same way, see
# aws-cloudformation/cloudformation-coverage-roadmap issue 1999.

resource "aws_secretsmanager_secret" "grafana_admin" {
  name_prefix             = "${var.name}-grafana-admin-"
  description             = "Grafana admin password of the QuasarDB monitoring server"
  kms_key_id              = var.kms_key_arn == "" ? null : var.kms_key_arn
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-grafana-admin" })
}

# The server's own CA with its key, or the certificate that the operator puts
# in its place. Only the server reads it.
resource "aws_secretsmanager_secret" "tls" {
  name_prefix             = "${var.name}-tls-"
  description             = "CA or certificate of the QuasarDB monitoring server"
  kms_key_id              = var.kms_key_arn == "" ? null : var.kms_key_arn
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-tls" })
}

# What a node needs to push: the token and the certificate of the CA.
resource "aws_secretsmanager_secret" "push" {
  name_prefix             = "${var.name}-push-"
  description             = "Push token and CA certificate of the QuasarDB monitoring server"
  kms_key_id              = var.kms_key_arn == "" ? null : var.kms_key_arn
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-push" })
}

## Bucket

# For metrics and logs. All of this exists only when the caller names no
# bucket. On a bucket that the caller names nothing is set: it has one policy
# and one lifecycle configuration, and they belong to its owner.
#
# A destroy fails while the bucket holds objects, because force_destroy is not
# set. CloudFormation cannot delete such a bucket either. The README has the
# order for a removal.
#
# The bucket has no versions: the server deletes what is past its retention,
# and an old version would stay and be paid for.
resource "aws_s3_bucket" "data" {
  count = local.creates_bucket ? 1 : 0

  bucket_prefix = local.bucket_prefix

  tags = merge(var.tags, { Name = "${var.name}-bucket" })
}

# With a customer managed key, S3 would call KMS for every object. A bucket key
# makes that one call for many of them.
resource "aws_s3_bucket_server_side_encryption_configuration" "data" {
  count = local.creates_bucket ? 1 : 0

  bucket = aws_s3_bucket.data[0].id

  rule {
    bucket_key_enabled = var.kms_key_arn != ""

    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn == "" ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn == "" ? null : var.kms_key_arn
    }
  }
}

# A destroy removes the settings of the bucket before it fails at a bucket that
# holds objects. This one stays until the bucket itself goes, so that a bucket
# that is left behind is still closed to the public.
resource "aws_s3_bucket_public_access_block" "data" {
  count = local.creates_bucket ? 1 : 0

  skip_destroy = true

  bucket                  = aws_s3_bucket.data[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Removes the parts of an upload that never finished, which no listing of
# objects shows. No rule may expire objects: the server deletes them itself
# after their retention, and needs every other one.
resource "aws_s3_bucket_lifecycle_configuration" "data" {
  count = local.creates_bucket ? 1 : 0

  bucket = aws_s3_bucket.data[0].id

  rule {
    id     = "abort-unfinished-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

data "aws_iam_policy_document" "bucket" {
  count = local.creates_bucket ? 1 : 0

  statement {
    sid       = "DenyPlainHttp"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [local.bucket_arn, "${local.bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "data" {
  count = local.creates_bucket ? 1 : 0

  bucket = aws_s3_bucket.data[0].id
  policy = data.aws_iam_policy_document.bucket[0].json

  # S3 refuses two of these changes to one bucket at the same time.
  depends_on = [aws_s3_bucket_public_access_block.data]
}

## IAM

data "aws_iam_policy_document" "assume_role" {
  statement {
    sid     = "AllowEc2AssumeRole"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "server" {
  # Session Manager is the way in: the instance has no key pair and no open SSH
  # port. These actions are what the agent needs for a session and for Run
  # Command. The AWS managed policies add more, such as reads of every Systems
  # Manager document in the account.
  statement {
    sid = "UseSessionManagerAndRunCommand"
    actions = [
      "ssm:UpdateInstanceInformation",
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
      "ec2messages:AcknowledgeMessage",
      "ec2messages:DeleteMessage",
      "ec2messages:FailMessage",
      "ec2messages:GetEndpoint",
      "ec2messages:GetMessages",
      "ec2messages:SendReply",
    ]
    resources = ["*"]
  }

  # Keeps an earlier value out of reach, here and for the TLS secret. A call
  # that names no stage gets the current version, which is how the server reads
  # both, so the condition must also hold when the stage is absent. A call that
  # names a version id would get any version, so no secret is read by one.
  statement {
    sid       = "ReadCurrentGrafanaAdminSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.grafana_admin.arn]

    condition {
      test     = "StringEqualsIfExists"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT"]
    }

    condition {
      test     = "Null"
      variable = "secretsmanager:VersionId"
      values   = ["true"]
    }
  }

  statement {
    sid       = "ReadCurrentTlsSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.tls.arn]

    condition {
      test     = "StringEqualsIfExists"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT"]
    }

    condition {
      test     = "Null"
      variable = "secretsmanager:VersionId"
      values   = ["true"]
    }
  }

  # The server also accepts the token before the current one, which a node uses
  # until it has read the new one.
  statement {
    sid       = "ReadPushSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.push.arn]

    condition {
      test     = "StringEqualsIfExists"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT", "AWSPREVIOUS"]
    }

    condition {
      test     = "Null"
      variable = "secretsmanager:VersionId"
      values   = ["true"]
    }
  }

  # The first boot fills the secrets. Later the server writes only a new token
  # or CA that an operator asks for, and the CA of a certificate that the
  # operator brings. The README shows how to take this permission away.
  statement {
    sid       = "WriteServerSecrets"
    actions   = ["secretsmanager:PutSecretValue"]
    resources = local.server_secret_arns
  }

  # Secrets Manager uses the key in the name of the caller. The key encrypts
  # the volumes too, but that is no work of the server role. The context limits
  # the role to these secrets.
  dynamic "statement" {
    for_each = var.kms_key_arn == "" ? [] : [var.kms_key_arn]

    content {
      sid       = "UseKeyOfServerSecrets"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [statement.value]

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:SecretARN"
        values   = local.server_secret_arns
      }
    }
  }

  # A bucket name says nothing about its owner, and a deleted name can be taken
  # by anybody. The condition, here and below, keeps the metrics and logs in
  # this account.
  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # The metrics are below mimir/ and the logs below loki/. Whatever else is in
  # a bucket that the caller names can be listed by the statement above, but
  # not read. A condition on the prefix there could turn the 404 for an object
  # that does not exist into a 403.
  statement {
    sid = "UseStoreObjects"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
    ]
    resources = ["${local.bucket_arn}/mimir/*", "${local.bucket_arn}/loki/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # Mimir has no authentication, and one request to it from any process on the
  # server marks all metrics for deletion. It does so by writing this object,
  # which nothing else needs: the retention works without it.
  statement {
    sid       = "DenyDeletionOfAllMetrics"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${local.bucket_arn}/mimir/*/markers/tenant-deletion-mark.json"]
  }

  # S3 uses the key in the name of the caller. The condition limits the role to
  # that.
  dynamic "statement" {
    for_each = var.kms_key_arn == "" ? [] : [var.kms_key_arn]

    content {
      sid       = "UseKeyOfBucket"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [statement.value]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${data.aws_region.current.region}.amazonaws.com"]
      }
    }
  }

  dynamic "statement" {
    for_each = var.alert_sns_topic_arn == "" ? [] : [var.alert_sns_topic_arn]

    content {
      sid       = "PublishAlerts"
      actions   = ["sns:Publish"]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_role" "server" {
  name_prefix          = local.iam_name_prefix
  description          = "Role of the QuasarDB monitoring server"
  assume_role_policy   = data.aws_iam_policy_document.assume_role.json
  permissions_boundary = var.permissions_boundary_arn == "" ? null : var.permissions_boundary_arn

  tags = merge(var.tags, { Name = "${var.name}-server" })
}

resource "aws_iam_role_policy" "server" {
  name   = "server"
  role   = aws_iam_role.server.id
  policy = data.aws_iam_policy_document.server.json
}

resource "aws_iam_instance_profile" "server" {
  name_prefix = local.iam_name_prefix
  role        = aws_iam_role.server.name

  tags = merge(var.tags, { Name = "${var.name}-server" })
}

# For the role of a node that pushes. A node reads the current version only,
# and never the TLS secret, which holds the key of the CA.
data "aws_iam_policy_document" "push" {
  statement {
    sid       = "ReadPushSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.push.arn]

    condition {
      test     = "StringEqualsIfExists"
      variable = "secretsmanager:VersionStage"
      values   = ["AWSCURRENT"]
    }

    condition {
      test     = "Null"
      variable = "secretsmanager:VersionId"
      values   = ["true"]
    }
  }

  # Another policy of the role may allow all secrets.
  statement {
    sid     = "DenyServerSecrets"
    effect  = "Deny"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      aws_secretsmanager_secret.grafana_admin.arn,
      aws_secretsmanager_secret.tls.arn,
    ]
  }

  dynamic "statement" {
    for_each = var.kms_key_arn == "" ? [] : [var.kms_key_arn]

    content {
      sid       = "UseKeyOfPushSecret"
      actions   = ["kms:Decrypt"]
      resources = [statement.value]

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:SecretARN"
        values   = [aws_secretsmanager_secret.push.arn]
      }
    }
  }
}

resource "aws_iam_policy" "push" {
  name_prefix = "${substr(var.name, 0, 30)}-push-"
  description = "Lets a node push to the QuasarDB monitoring server"
  policy      = data.aws_iam_policy_document.push.json

  tags = merge(var.tags, { Name = "${var.name}-push" })
}

## Data volume

# Takes its zone from the subnet and not from the instance, so that it exists
# while instance_enabled is false.
resource "aws_ebs_volume" "data" {
  availability_zone = data.aws_subnet.server.availability_zone
  type              = "gp3"
  size              = var.data_volume_size_gb
  iops              = var.data_volume_iops
  throughput        = var.data_volume_throughput_mibps
  encrypted         = true
  kms_key_id        = var.kms_key_arn == "" ? null : var.kms_key_arn

  tags = merge(var.tags, { Name = "${var.name}-data" })

  # A new zone or key would replace the volume and delete what is on it.
  # The zone also counts as new when a depends_on on the module call defers the
  # subnet lookup, although nothing moved. A real move to another zone or key
  # is refused by the network interface below.
  lifecycle {
    ignore_changes = [availability_zone, kms_key_id]

    # EC2 finds these two only when it makes or changes the volume, and then the
    # apply can have removed the instance. Every gp3 volume may have 3000 IOPS,
    # also one that is too small for them by the ratio.
    precondition {
      condition     = var.data_volume_iops <= max(3000, 500 * var.data_volume_size_gb)
      error_message = "A data volume of ${var.data_volume_size_gb} GiB cannot have ${var.data_volume_iops} IOPS. AWS allows at most 500 per GiB, and 3000 for a volume of any size."
    }

    precondition {
      condition     = var.data_volume_throughput_mibps <= 0.25 * var.data_volume_iops
      error_message = "A data volume with ${var.data_volume_iops} IOPS cannot have a throughput of ${var.data_volume_throughput_mibps} MiB/s. AWS allows at most 0.25 MiB/s per IOPS."
    }
  }
}

## Network interface

# A resource of its own, so that the address the nodes push to survives a
# replacement of the instance.
# The provider keeps the interface when private_ip is set to the address it
# already has, or is emptied. CloudFormation replaces it on every change of
# that value.
resource "aws_network_interface" "server" {
  description     = "QuasarDB monitoring server"
  subnet_id       = var.subnet_id
  private_ips     = var.private_ip == "" ? null : [var.private_ip]
  security_groups = [aws_security_group.server.id]

  tags = merge(var.tags, { Name = "${var.name}-server" })

  # What cannot work is refused at plan time, before the interface and the
  # instance that uses it are replaced.
  lifecycle {
    precondition {
      condition     = data.aws_subnet.server.vpc_id == var.vpc_id
      error_message = "The subnet ${var.subnet_id} is not in the VPC ${var.vpc_id}."
    }

    # An interface inherits this setting from its subnet when it is created,
    # and an instance that is launched with it then gets a public address.
    precondition {
      condition     = !data.aws_subnet.server.map_public_ip_on_launch
      error_message = "The subnet ${var.subnet_id} assigns public IPv4 addresses. The server is meant for a private network, so it needs a private subnet."
    }

    precondition {
      condition     = local.private_ip_is_usable
      error_message = "The private IP ${var.private_ip} is not a usable address of the subnet ${var.subnet_id}. AWS keeps the first four addresses and the last one."
    }

    precondition {
      condition     = aws_ebs_volume.data.availability_zone == data.aws_subnet.server.availability_zone
      error_message = "The data volume is in another availability zone than the subnet ${var.subnet_id}. A volume cannot move, see \"Move to another zone\" in the README."
    }

    precondition {
      condition     = var.kms_key_arn == "" ? true : aws_ebs_volume.data.kms_key_id == var.kms_key_arn
      error_message = "The data volume is encrypted with another key than ${var.kms_key_arn}. A volume cannot change its key."
    }
  }
}

## Instance

# CloudFormation creates a replacement instance before it deletes the old one,
# which cannot work while the old one holds the network interface and the data
# volume. An AMI change there takes two updates: instance disabled, then
# enabled with the new AMI. Terraform deletes first and needs no such step; it
# has the same switch so that the two stay equivalent.
resource "aws_instance" "server" {
  count = var.instance_enabled ? 1 : 0

  ami                  = local.ami_id
  instance_type        = var.instance_type
  iam_instance_profile = aws_iam_instance_profile.server.name
  monitoring           = false

  # The AMI applies the settings at every boot. A changed setting therefore
  # needs the stop and start that the provider does on a user-data change, and
  # not a new instance.
  user_data                   = local.user_data
  user_data_replace_on_change = false

  # Whether the instance gets a public address depends on this interface, which
  # is why a subnet that assigns them is refused there.
  primary_network_interface {
    network_interface_id = aws_network_interface.server.id
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    kms_key_id            = var.kms_key_arn == "" ? null : var.kms_key_arn
    delete_on_termination = true

    # The name of the instance: CloudFormation can only copy the tags of the
    # instance to its root volume.
    tags = merge(var.tags, { Name = "${var.name}-server" })
  }

  tags = merge(var.tags, { Name = "${var.name}-server" })

  # The first boot fills the three secrets, so the network and the permissions
  # must be in place before the instance starts. The server waits ten minutes
  # for its data volume, so that must exist too. The bucket has its settings
  # before the first object, and keeps them until the server is gone.
  depends_on = [
    aws_ebs_volume.data,
    aws_iam_role_policy.server,
    aws_s3_bucket_lifecycle_configuration.data,
    aws_s3_bucket_policy.data,
    aws_s3_bucket_public_access_block.data,
    aws_s3_bucket_server_side_encryption_configuration.data,
    aws_vpc_security_group_egress_rule.https,
  ]

  # EC2 finds these mistakes only at launch, when a replaced instance is
  # already gone. Here they fail the plan and the old one keeps running.
  lifecycle {
    precondition {
      condition     = one(data.aws_ami.server[*].state) == "available"
      error_message = "The image ${local.ami_id} is not available."
    }

    precondition {
      condition     = contains(flatten(data.aws_ec2_instance_type.server[*].supported_architectures), one(data.aws_ami.server[*].architecture))
      error_message = "The instance type ${var.instance_type} cannot run the image ${local.ami_id}, which is built for another architecture."
    }

    precondition {
      condition     = var.root_volume_size_gb >= local.image_root_volume_size_gb
      error_message = "The root volume is smaller than the root snapshot of the image ${local.ami_id}."
    }
  }
}

# The AMI looks for the data volume under this device name.
resource "aws_volume_attachment" "data" {
  count = var.instance_enabled ? 1 : 0

  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data.id
  instance_id = aws_instance.server[0].id

  # A volume that is still mounted does not detach. Stopping the instance
  # first unmounts it cleanly.
  stop_instance_before_detaching = true
}
