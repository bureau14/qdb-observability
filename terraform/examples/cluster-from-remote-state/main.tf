# A cluster in a root of its own, which reads where to push from the state of
# the server. The cluster is the test fixture of this repository. Put your own
# cluster in its place: it needs the same one object.

# The state that terraform/examples/monitoring-server keeps in its directory.
# Apply that root first, and destroy it last.
#
# Only the outputs of a root are visible here, not those of a module in it. So
# the root of the server must declare the output "ingest" itself.
#
# Whoever reads the outputs can read that whole state. It holds no value of a
# secret.
#
# This reads the workspace "default" of the server's root, whatever workspace
# is selected here. For another one, set workspace = "<name>" beside backend.
# The local backend then ignores path and also needs, in config,
# workspace_dir = "${path.module}/../monitoring-server/terraform.tfstate.d".
data "terraform_remote_state" "monitoring" {
  backend = "local"

  config = {
    path = "${path.module}/../monitoring-server/terraform.tfstate"
  }

  # For a state in S3, in place of the two settings above:
  #
  # backend = "s3"
  #
  # config = {
  #   bucket = "example-tofu-state"
  #   key    = "monitoring-server/terraform.tfstate"
  #   region = "us-east-1"
  # }
}

# WARNING: the database of the fixture is on the root volumes of its nodes. A
# change of an image, of the name or of the server's URLs replaces the nodes
# and destroys their data. So does another push secret, which the server gets
# with a new name or after somebody deleted the old one. The URLs and the ARN of
# the secret are read at every plan, so a dns_name that the server gets later
# does that in the next apply here.
module "cluster" {
  # This path works only in a checkout of this repository. Elsewhere, use
  # github.com/bureau14/qdb-observability//fixtures/opentofu/cluster?ref=<commit>
  source = "../../../fixtures/opentofu/cluster"

  name = var.name
  tags = var.tags

  vpc_id    = var.vpc_id
  subnet_id = var.subnet_id

  qdbd_ami_id = var.qdbd_ami_id
  rest_ami_id = var.rest_ami_id

  ingest = data.terraform_remote_state.monitoring.outputs.ingest
}
