# A test fixture, not a supported deployment: a secured QuasarDB cluster and
# one REST instance with a small workload, all of which push their metrics
# and logs to a monitoring server.
#
# WARNING: the database lives on the root volumes of the nodes. Every change
# of an image, of the instance user-data (the name, the node count, where the
# instances push) or of a secret replaces nodes and destroys their data
# without a further question. That is fine for a fixture and for nothing else.

data "aws_partition" "current" {}

locals {
  node_names = [for i in range(var.node_count) : "${var.name}-node-${i + 1}"]
  rest_name  = "${var.name}-rest"

  node_addresses = aws_network_interface.node[*].private_ip
  cluster_uri    = "qdb://${join(",", [for a in local.node_addresses : "${a}:2836"])}"

  # The settings of the node component of qdb-observability. This file is all
  # that a deployment hands to it. With the two URLs of the server it needs no
  # QDB_OBS_SERVER, from which it would make them.
  node_env = <<-EOT
    QDB_OBS_REMOTE_WRITE_URL=${var.ingest.remote_write_url}
    QDB_OBS_LOKI_URL=${var.ingest.loki_push_url}
    QDB_OBS_PUSH_SECRET_ID=${var.ingest.push_secret_arn}
    QDB_OBS_CLUSTER=${var.name}
  EOT
}

## Security group

# WARNING, do not copy these two rules to a real deployment: the fixture
# instances reach each other on every port and protocol, and everything on
# the internet. A real cluster admits the ports it uses, from the hosts that
# use them. Nobody else is admitted here; operators come in through Session
# Manager.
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

# One secret per kind of reader. All are created empty. Node 1 makes the keys
# at its first boot and stores them here, so no key is in the state or in
# user-data.
#
# WARNING: with a recovery window of 0 days a deleted secret is gone at once.
# That lets a fixture be destroyed and made again; keep the default window for
# keys that matter.

# The cluster's private key, its public key, the user list and the monitoring
# user's key.
resource "aws_secretsmanager_secret" "node_keys" {
  name_prefix             = "${var.name}-node-keys-"
  description             = "Keys that the QuasarDB nodes of the observability fixture need"
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-node-keys" })
}

# The cluster's public key and the keys of the users qdb_rest and workload.
resource "aws_secretsmanager_secret" "client_keys" {
  name_prefix             = "${var.name}-client-keys-"
  description             = "Keys that the REST instance of the observability fixture needs"
  recovery_window_in_days = 0

  tags = merge(var.tags, { Name = "${var.name}-client-keys" })
}

# Only the monitoring user's key, in the form that the node component of
# qdb-observability reads.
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

# Node 1 makes the keys, so it alone may write. DescribeSecret tells it
# whether a secret is still empty.
data "aws_iam_policy_document" "first_node" {
  statement {
    sid = "PublishFixtureKeys"
    actions = [
      "secretsmanager:DescribeSecret",
      "secretsmanager:GetSecretValue",
      "secretsmanager:PutSecretValue",
    ]
    resources = [
      aws_secretsmanager_secret.node_keys.arn,
      aws_secretsmanager_secret.client_keys.arn,
      aws_secretsmanager_secret.monitoring_user.arn,
    ]
  }
}

data "aws_iam_policy_document" "other_node" {
  statement {
    sid     = "ReadNodeKeys"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      aws_secretsmanager_secret.node_keys.arn,
      aws_secretsmanager_secret.monitoring_user.arn,
    ]
  }
}

data "aws_iam_policy_document" "rest" {
  statement {
    sid       = "ReadClientKeys"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.client_keys.arn]
  }
}

# One role for each kind of instance.
locals {
  role_policies = {
    first-node = data.aws_iam_policy_document.first_node.json
    other-node = data.aws_iam_policy_document.other_node.json
    rest       = data.aws_iam_policy_document.rest.json
  }
}

resource "aws_iam_role" "fixture" {
  for_each = local.role_policies

  # A role's name prefix holds at most 38 characters.
  name_prefix        = "${substr(var.name, 0, 26)}-${each.key}-"
  description        = "Role of the QuasarDB observability fixture (${each.key})"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json

  tags = merge(var.tags, { Name = "${var.name}-${each.key}" })
}

resource "aws_iam_role_policy" "fixture" {
  for_each = local.role_policies

  name   = "fixture"
  role   = aws_iam_role.fixture[each.key].id
  policy = each.value
}

resource "aws_iam_role_policy_attachment" "ssm" {
  for_each = local.role_policies

  role       = aws_iam_role.fixture[each.key].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedEC2InstanceDefaultPolicy"
}

# Every instance pushes, so every role may read the push secret of the
# monitoring server.
resource "aws_iam_role_policy_attachment" "push" {
  for_each = local.role_policies

  role       = aws_iam_role.fixture[each.key].name
  policy_arn = var.ingest.push_policy_arn
}

resource "aws_iam_instance_profile" "fixture" {
  for_each = local.role_policies

  name_prefix = "${substr(var.name, 0, 26)}-${each.key}-"
  role        = aws_iam_role.fixture[each.key].name

  tags = merge(var.tags, { Name = "${var.name}-${each.key}" })
}

## qdbd nodes

# The interfaces exist before the instances, so that every node can be told
# the address of node 1.
resource "aws_network_interface" "node" {
  count = var.node_count

  description     = "QuasarDB observability fixture node ${count.index + 1}"
  subnet_id       = var.subnet_id
  security_groups = [aws_security_group.cluster.id, var.ingest.ingest_client_security_group_id]

  tags = merge(var.tags, { Name = local.node_names[count.index] })
}

resource "aws_instance" "node" {
  count = var.node_count

  ami                  = var.qdbd_ami_id
  instance_type        = var.instance_type
  iam_instance_profile = aws_iam_instance_profile.fixture[count.index == 0 ? "first-node" : "other-node"].name

  # Only node 1 is told of the secrets that it alone fills.
  user_data_replace_on_change = true
  user_data                   = <<-EOT
    #cloud-config
    write_files:
      - path: /etc/qdb-fixture/fixture.env
        content: |
          FIXTURE_NODE_SECRET_ID=${aws_secretsmanager_secret.node_keys.arn}
          FIXTURE_CLIENT_SECRET_ID=${count.index == 0 ? aws_secretsmanager_secret.client_keys.arn : ""}
          FIXTURE_MONITORING_SECRET_ID=${count.index == 0 ? aws_secretsmanager_secret.monitoring_user.arn : ""}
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
    aws_iam_role_policy_attachment.push,
    aws_iam_role_policy_attachment.ssm,
    aws_vpc_security_group_egress_rule.all,
  ]
}

## REST instance

resource "aws_network_interface" "rest" {
  description     = "QuasarDB observability fixture REST instance"
  subnet_id       = var.subnet_id
  security_groups = [aws_security_group.cluster.id, var.ingest.ingest_client_security_group_id]

  tags = merge(var.tags, { Name = local.rest_name })
}

resource "aws_instance" "rest" {
  ami                  = var.rest_ami_id
  instance_type        = var.instance_type
  iam_instance_profile = aws_iam_instance_profile.fixture["rest"].name

  user_data_replace_on_change = true
  user_data                   = <<-EOT
    #cloud-config
    write_files:
      - path: /etc/qdb-fixture/fixture.env
        content: |
          FIXTURE_CLIENT_SECRET_ID=${aws_secretsmanager_secret.client_keys.arn}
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
    aws_iam_role_policy_attachment.push,
    aws_iam_role_policy_attachment.ssm,
    aws_vpc_security_group_egress_rule.all,
  ]
}
