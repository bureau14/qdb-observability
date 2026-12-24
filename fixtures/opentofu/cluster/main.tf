# A test fixture, not a supported deployment: a secured QuasarDB cluster and
# one REST instance with a small workload, all of which push their metrics
# and logs to a monitoring server.
#
# Changing where they push replaces the instances, and with them the data of
# the cluster.

data "aws_partition" "current" {}

locals {
  node_names = [for i in range(var.node_count) : "${var.name}-node-${i + 1}"]
  rest_name  = "${var.name}-rest"

  node_addresses = aws_network_interface.node[*].private_ip
  cluster_uri    = "qdb://${join(",", [for a in local.node_addresses : "${a}:2836"])}"

  # The settings of the node component of qdb-observability. This file is all
  # that a deployment hands to it.
  node_env = <<-EOT
    QDB_OBS_SERVER=${var.monitoring_server_address}
    QDB_OBS_CLUSTER=${var.name}
  EOT
}

## Security group

# The fixture instances talk to each other without limits and accept nothing
# from anyone else. Operators come in through Session Manager.
resource "aws_security_group" "cluster" {
  name_prefix = "${var.name}-cluster-"
  description = "QuasarDB observability fixture"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.name}-cluster" })
}

resource "aws_vpc_security_group_ingress_rule" "cluster" {
  security_group_id            = aws_security_group.cluster.id
  description                  = "Between fixture instances"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.cluster.id

  tags = var.tags
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.cluster.id
  description       = "All outbound traffic"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = var.tags
}

## Secrets

# Both are created empty. Node 1 makes the keys at its first boot and stores
# them here, so no key is in the state or in user-data.

resource "aws_secretsmanager_secret" "bundle" {
  name_prefix             = "${var.name}-cluster-keys-"
  description             = "Keys of the QuasarDB observability fixture cluster"
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-cluster-keys" })
}

resource "aws_secretsmanager_secret" "monitoring_user" {
  name_prefix             = "${var.name}-monitoring-user-"
  description             = "Key of the QuasarDB monitoring user of the observability fixture"
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-monitoring-user" })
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

# One role for all fixture instances. Only node 1 writes the secrets.
data "aws_iam_policy_document" "fixture" {
  statement {
    sid = "ReadWriteFixtureSecrets"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:PutSecretValue",
    ]
    resources = [
      aws_secretsmanager_secret.bundle.arn,
      aws_secretsmanager_secret.monitoring_user.arn,
    ]
  }
}

resource "aws_iam_role" "fixture" {
  name_prefix        = "${substr(var.name, 0, 29)}-fixture-"
  description        = "Role of the QuasarDB observability fixture instances"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json

  tags = merge(var.tags, { Name = "${var.name}-fixture" })
}

resource "aws_iam_role_policy" "fixture" {
  name   = "fixture"
  role   = aws_iam_role.fixture.id
  policy = data.aws_iam_policy_document.fixture.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.fixture.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedEC2InstanceDefaultPolicy"
}

resource "aws_iam_instance_profile" "fixture" {
  name_prefix = "${substr(var.name, 0, 29)}-fixture-"
  role        = aws_iam_role.fixture.name

  tags = merge(var.tags, { Name = "${var.name}-fixture" })
}

## qdbd nodes

# The interfaces exist before the instances, so that every node can be told
# the address of node 1.
resource "aws_network_interface" "node" {
  count = var.node_count

  description     = "QuasarDB observability fixture node ${count.index + 1}"
  subnet_id       = var.subnet_id
  security_groups = [aws_security_group.cluster.id, var.ingest_client_security_group_id]

  tags = merge(var.tags, { Name = local.node_names[count.index] })
}

resource "aws_instance" "node" {
  count = var.node_count

  ami                  = var.qdbd_ami_id
  instance_type        = var.instance_type
  iam_instance_profile = aws_iam_instance_profile.fixture.name

  user_data_replace_on_change = true
  user_data                   = <<-EOT
    #cloud-config
    write_files:
      - path: /etc/qdb-fixture/fixture.env
        content: |
          FIXTURE_BUNDLE_SECRET_ID=${aws_secretsmanager_secret.bundle.arn}
          FIXTURE_MONITORING_SECRET_ID=${aws_secretsmanager_secret.monitoring_user.arn}
          FIXTURE_NODE_INDEX=${count.index + 1}
          FIXTURE_NODE_COUNT=${var.node_count}
          FIXTURE_SEED=${count.index == 0 ? "" : local.node_addresses[0]}
      - path: /etc/qdb-observability/node.env
        content: |
          ${indent(6, trimspace(local.node_env))}
          QDB_OBS_HOST=${local.node_names[count.index]}
          QDB_OBS_USER_SECURITY_SECRET_ID=${aws_secretsmanager_secret.monitoring_user.arn}
  EOT

  primary_network_interface {
    network_interface_id = aws_network_interface.node[count.index].id
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 16
    encrypted   = true

    tags = merge(var.tags, { Name = local.node_names[count.index] })
  }

  tags = merge(var.tags, { Name = local.node_names[count.index] })

  depends_on = [
    aws_iam_role_policy.fixture,
    aws_iam_role_policy_attachment.ssm,
    aws_vpc_security_group_egress_rule.all,
  ]
}

## REST instance

resource "aws_network_interface" "rest" {
  description     = "QuasarDB observability fixture REST instance"
  subnet_id       = var.subnet_id
  security_groups = [aws_security_group.cluster.id, var.ingest_client_security_group_id]

  tags = merge(var.tags, { Name = local.rest_name })
}

resource "aws_instance" "rest" {
  ami                  = var.rest_ami_id
  instance_type        = var.instance_type
  iam_instance_profile = aws_iam_instance_profile.fixture.name

  user_data_replace_on_change = true
  user_data                   = <<-EOT
    #cloud-config
    write_files:
      - path: /etc/qdb-fixture/fixture.env
        content: |
          FIXTURE_BUNDLE_SECRET_ID=${aws_secretsmanager_secret.bundle.arn}
          FIXTURE_CLUSTER_URI=${local.cluster_uri}
      - path: /etc/qdb-observability/node.env
        content: |
          ${indent(6, trimspace(local.node_env))}
          QDB_OBS_HOST=${local.rest_name}
  EOT

  primary_network_interface {
    network_interface_id = aws_network_interface.rest.id
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 16
    encrypted   = true

    tags = merge(var.tags, { Name = local.rest_name })
  }

  tags = merge(var.tags, { Name = local.rest_name })

  depends_on = [
    aws_iam_role_policy.fixture,
    aws_iam_role_policy_attachment.ssm,
    aws_vpc_security_group_egress_rule.all,
  ]
}
