# A monitoring server and a cluster that pushes to it, in one root. The cluster
# is the test fixture of this repository. Put your own cluster in its place: it
# needs the same one object.
#
# The server stores the metrics and logs in a bucket that it creates here. AWS
# deletes no bucket that holds objects, so to remove everything, first apply
# with instance_enabled = false, then empty the bucket that the output
# bucket_name names, and then run the destroy.

module "monitoring_server" {
  # This path, and that of the cluster below, work only in a checkout of this
  # repository. Elsewhere, use
  # github.com/bureau14/qdb-observability//terraform/modules/monitoring-server?ref=<commit>
  # and the same with fixtures/opentofu/cluster.
  source = "../../modules/monitoring-server"

  name             = var.server_name
  tags             = var.tags
  instance_enabled = var.instance_enabled

  vpc_id    = var.vpc_id
  subnet_id = var.subnet_id

  ui_ingress_cidr              = var.ui_ingress_cidr
  ui_ingress_prefix_list_id    = var.ui_ingress_prefix_list_id
  ui_ingress_security_group_id = var.ui_ingress_security_group_id
}

# The cluster uses the security group and the policy of the server. Because it
# takes them from the output, it is created after them, and the destroy removes
# it before them. It can stay while the server is disabled.
#
# WARNING: the database of the fixture is on the root volumes of its nodes. A
# change of an image, of the cluster's name or of the server's URLs replaces
# the nodes and destroys their data. So does another push secret, which the
# server gets with a new server_name or after somebody deleted the old one.
module "cluster" {
  source = "../../../fixtures/opentofu/cluster"

  name = var.cluster_name
  tags = var.tags

  vpc_id    = var.vpc_id
  subnet_id = var.subnet_id

  qdbd_ami_id = var.qdbd_ami_id
  rest_ami_id = var.rest_ami_id

  ingest = module.monitoring_server.ingest
}
