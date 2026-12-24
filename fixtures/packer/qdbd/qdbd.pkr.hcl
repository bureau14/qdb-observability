packer {
  required_version = ">= 1.10.0, < 2.0.0"

  required_plugins {
    amazon = {
      version = ">= 1.3.0, < 2.0.0"
      source  = "github.com/hashicorp/amazon"
    }
  }
}

# A test fixture, not a supported image: a plain QuasarDB node that carries
# the node component of qdb-observability.

## Variables

variable "region" {
  type        = string
  description = "AWS region to build in. The image is registered in this region."
}

variable "vpc_id" {
  type        = string
  description = "VPC of the build instance."

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "The vpc_id must be the ID of a VPC, vpc- and hexadecimal digits."
  }
}

variable "subnet_id" {
  type        = string
  description = "Subnet of the build instance. It needs a route to the internet for package downloads."

  validation {
    condition     = can(regex("^subnet-[0-9a-f]+$", var.subnet_id))
    error_message = "The subnet_id must be the ID of a subnet, subnet- and hexadecimal digits."
  }
}

# The Amazon plugin takes an empty list as 0.0.0.0/0, so empty is refused too.
variable "ssh_source_cidrs" {
  type        = list(string)
  description = "CIDR ranges that Packer connects from. The temporary security group opens SSH to these and to nothing else."

  validation {
    condition = length(var.ssh_source_cidrs) > 0 && alltrue([
      for c in var.ssh_source_cidrs : can(cidrhost(c, 0)) && !can(regex("/0+$", c))
    ])
    error_message = "The ssh_source_cidrs must name at least one CIDR range, such as 10.0.0.0/16, and none that covers every address."
  }
}

variable "associate_public_ip_address" {
  type        = bool
  default     = false
  description = "Give the build instance a public address. The default builds over the private address, which the machine that runs Packer must be able to reach."
}

variable "architecture" {
  type        = string
  default     = "arm64"
  description = "CPU architecture of the image: arm64 or amd64."

  validation {
    condition     = contains(["arm64", "amd64"], var.architecture)
    error_message = "The architecture must be arm64 or amd64."
  }
}

variable "instance_type" {
  type        = string
  default     = ""
  description = "Instance type of the build instance. Empty selects a small type of the chosen architecture."
}

variable "name" {
  type        = string
  default     = "QuasarDB-Observability-Fixture-Qdbd"
  description = "Friendly name. The image is named <name>-<YYYYMMDDhhmmss> and tagged Name with the same value."
}

variable "asset_type" {
  type        = string
  default     = "Support"
  description = "Value of the QdbAssetType tag."
}

variable "qdb_version" {
  type        = string
  default     = "3.14.4"
  description = "QuasarDB version to install."

  validation {
    condition     = can(regex("^[0-9]+[.][0-9]+[.][0-9]+$", var.qdb_version))
    error_message = "The qdb_version must have three numbers, such as 3.14.4."
  }
}

## Locals

locals {
  # EC2 and Debian name the 64-bit x86 architecture differently.
  ec2_architecture = { arm64 = "arm64", amd64 = "x86_64" }[var.architecture]
  default_type     = { arm64 = "t4g.small", amd64 = "t3.small" }[var.architecture]
  instance_type    = var.instance_type != "" ? var.instance_type : local.default_type

  ami_name = format("%s-%s", var.name, formatdate("YYYYMMDDhhmmss", timestamp()))

  build_tags = {
    Name         = "${var.name}-build"
    QdbAssetType = var.asset_type
  }

  build_dir = "/tmp/qdb-observability-build"
  repo_root = "${path.root}/../../.."
}

## Source

source "amazon-ebs" "qdbd" {
  region        = var.region
  ami_name      = local.ami_name
  instance_type = local.instance_type

  source_ami_filter {
    owners      = ["amazon"]
    most_recent = true
    filters = {
      name                = "debian-13-${var.architecture}-*"
      architecture        = local.ec2_architecture
      virtualization-type = "hvm"
      root-device-type    = "ebs"
    }
  }

  vpc_id                                = var.vpc_id
  subnet_id                             = var.subnet_id
  associate_public_ip_address           = var.associate_public_ip_address
  ssh_interface                         = var.associate_public_ip_address ? "public_ip" : "private_ip"
  temporary_security_group_source_cidrs = var.ssh_source_cidrs
  ssh_username                          = "admin"
  ssh_timeout                           = "10m"
  temporary_key_pair_type               = "ed25519"

  imds_support = "v2.0"
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  launch_block_device_mappings {
    device_name           = "/dev/xvda"
    volume_size           = 16
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name            = local.ami_name
    QdbAssetType    = var.asset_type
    QuasardbVersion = var.qdb_version
    SourceAmiId     = "{{ .SourceAMI }}"
    SourceAmiName   = "{{ .SourceAMIName }}"
  }
  snapshot_tags = {
    Name         = local.ami_name
    QdbAssetType = var.asset_type
  }
  run_tags        = local.build_tags
  run_volume_tags = local.build_tags
}

## Build

build {
  sources = ["source.amazon-ebs.qdbd"]

  # cloud-init exits with 1 when the first boot failed and with 2 after an
  # error that it recovered from.
  provisioner "shell" {
    inline = [
      "rc=0; cloud-init status --wait || rc=$?",
      "if [ $rc -ne 0 ]; then echo \"cloud-init ended with exit status $rc\"; cloud-init status --long || true; fi",
      "if [ $rc -ne 0 ] && [ $rc -ne 2 ]; then exit 1; fi",
      "mkdir -p ${local.build_dir}/files ${local.build_dir}/node",
    ]
  }

  provisioner "file" {
    source      = "${path.root}/../common/files/"
    destination = "${local.build_dir}/files"
  }

  provisioner "file" {
    source      = "${path.root}/files/"
    destination = "${local.build_dir}/files"
  }

  # The node component, uploaded and installed the way any image build
  # outside this repository does it: copy node/, run node/install.sh.
  provisioner "file" {
    source      = "${local.repo_root}/node/"
    destination = "${local.build_dir}/node"
  }

  provisioner "shell" {
    execute_command = "sudo env {{ .Vars }} bash '{{ .Path }}'"
    environment_vars = [
      "DEB_ARCH=${var.architecture}",
      "QDB_VERSION=${var.qdb_version}",
    ]
    scripts = [
      "${local.repo_root}/packer/common/scripts/base.sh",
      "${path.root}/scripts/install.sh",
      "${local.repo_root}/packer/common/scripts/cleanup.sh",
      "${path.root}/scripts/check-image.sh",
    ]
  }

  post-processor "manifest" {
    output     = "${path.root}/packer-manifest.json"
    strip_path = true
  }
}
