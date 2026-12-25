packer {
  required_version = ">= 1.10.0, < 2.0.0"

  required_plugins {
    amazon = {
      version = ">= 1.3.0, < 2.0.0"
      source  = "github.com/hashicorp/amazon"
    }
  }
}

## Variables

variable "region" {
  type        = string
  description = "AWS region to build in. The image is registered in this region."
}

variable "vpc_id" {
  type        = string
  description = "VPC of the build instance."
}

variable "subnet_id" {
  type        = string
  description = "Subnet of the build instance. It needs a route to the internet for package downloads."
}

variable "ssh_source_cidrs" {
  type        = list(string)
  description = "CIDR ranges that Packer connects from, as narrow as possible: the /32 of one machine is enough. The temporary security group opens SSH to these and to nothing else."

  # Packer opens SSH to every address when the list is empty.
  validation {
    condition     = length(var.ssh_source_cidrs) > 0
    error_message = "The list of SSH source ranges must not be empty."
  }
  validation {
    condition     = alltrue([for c in var.ssh_source_cidrs : can(cidrhost(c, 0))])
    error_message = "Every SSH source range must be a valid CIDR range, such as 10.0.0.0/16."
  }
  validation {
    condition     = alltrue([for c in var.ssh_source_cidrs : length(regexall("/0+$", c)) == 0])
    error_message = "An SSH source range must not cover every address: 0.0.0.0/0 and ::/0 are refused."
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

variable "source_ami" {
  type        = string
  default     = ""
  description = "Debian 13 image to build from, for a build that can be repeated. Empty selects the newest one. It must match the filter of the source block."
}

variable "instance_type" {
  type        = string
  default     = ""
  description = "Instance type of the build instance. Empty selects a small type of the chosen architecture."
}

variable "name" {
  type        = string
  default     = "QuasarDB-Monitoring-Server"
  description = "Friendly name. The image is named <name>-<YYYYMMDDhhmmss> and tagged Name with the same value."
}

variable "asset_type" {
  type        = string
  default     = "Support"
  description = "Value of the QdbAssetType tag."
}

variable "root_volume_size_gb" {
  type        = number
  default     = 16
  description = "Size of the root volume of the image, in GiB. State is kept on a separate data volume."

  validation {
    condition     = var.root_volume_size_gb >= 8 && floor(var.root_volume_size_gb) == var.root_volume_size_gb
    error_message = "The root volume size must be a whole number of GiB, 8 or more."
  }
}

variable "grafana_version" {
  type        = string
  default     = "13.4.1"
  description = "Version of the grafana package."
}

variable "mimir_version" {
  type        = string
  default     = "3.2.7"
  description = "Version of the mimir package. Read the release notes before a change: the server relies on the classic architecture and on the experimental setting block_ranges_period."
}

variable "loki_version" {
  type        = string
  default     = "3.7.11"
  description = "Version of the loki package."
}

variable "alloy_version" {
  type        = string
  default     = "1.23.0"
  description = "Version of the alloy package, for the server's own metrics and logs."
}

variable "prometheus_version" {
  type        = string
  default     = "3.13.7"
  description = "Version of Prometheus. 3.13 is a long-term support release."
}

variable "prometheus_sha256" {
  type = map(string)
  default = {
    arm64 = "ae7a89897e666e98ccf7ebd92fad605a62d49123529d18ac1106fcdc326bbe92"
    amd64 = "69b8fa6c5edd912da5f5ad1d8a89520c325cd859a0838b30bf98621e593dac89"
  }
  description = "SHA-256 of the Prometheus release archive per architecture. Changes together with prometheus_version."

  validation {
    condition     = alltrue([for a in ["arm64", "amd64"] : can(regex("^[0-9a-f]{64}$", var.prometheus_sha256[a]))])
    error_message = "The map must hold a SHA-256 in lowercase hexadecimal for arm64 and for amd64."
  }
}

## Locals

locals {
  # EC2 and Debian name the 64-bit x86 architecture differently.
  ec2_architecture = { arm64 = "arm64", amd64 = "x86_64" }[var.architecture]
  default_type     = { arm64 = "t4g.medium", amd64 = "t3.medium" }[var.architecture]
  instance_type    = var.instance_type != "" ? var.instance_type : local.default_type

  ami_name = format("%s-%s", var.name, formatdate("YYYYMMDDhhmmss", timestamp()))

  build_tags = {
    Name         = "${var.name}-build"
    QdbAssetType = var.asset_type
  }

  build_dir = "/tmp/qdb-observability-build"
}

## Source

source "amazon-ebs" "monitoring_server" {
  region        = var.region
  ami_name      = local.ami_name
  instance_type = local.instance_type

  # The newest Debian 13 image is looked up by name. "debian-13-*" would also
  # match the backports images. With source_ami set, the filter only checks
  # that image.
  source_ami = var.source_ami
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

  # IMDSv2 only, on the build instance and on every instance of the image.
  imds_support = "v2.0"
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  launch_block_device_mappings {
    device_name           = "/dev/xvda"
    volume_size           = var.root_volume_size_gb
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name          = local.ami_name
    QdbAssetType  = var.asset_type
    SourceAmiId   = "{{ .SourceAMI }}"
    SourceAmiName = "{{ .SourceAMIName }}"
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
  sources = ["source.amazon-ebs.monitoring_server"]

  # The first boot of the base image is still configuring itself. cloud-init
  # exits with 2 after an error that it recovered from, and with 1 after one
  # that it did not.
  provisioner "shell" {
    inline = [
      "rc=0; cloud-init status --wait >/dev/null || rc=$?",
      "if [ $rc -ne 0 ]; then cloud-init status --long || true; fi",
      "if [ $rc -eq 2 ]; then echo 'note: cloud-init reports a recoverable error; the build goes on'; elif [ $rc -ne 0 ]; then echo 'cloud-init failed' >&2; exit 1; fi",
      "mkdir -p ${local.build_dir}/files ${local.build_dir}/node",
    ]
  }

  provisioner "file" {
    source      = "${path.root}/files/"
    destination = "${local.build_dir}/files"
  }

  # The node component of this repository, installed the way any other
  # image build installs it.
  provisioner "file" {
    source      = "${path.root}/../../node/"
    destination = "${local.build_dir}/node"
  }

  provisioner "shell" {
    execute_command = "sudo env {{ .Vars }} bash '{{ .Path }}'"
    environment_vars = [
      "DEB_ARCH=${var.architecture}",
      "GRAFANA_VERSION=${var.grafana_version}",
      "MIMIR_VERSION=${var.mimir_version}",
      "LOKI_VERSION=${var.loki_version}",
      "ALLOY_VERSION=${var.alloy_version}",
      "PROMETHEUS_VERSION=${var.prometheus_version}",
      "PROMETHEUS_SHA256=${var.prometheus_sha256[var.architecture]}",
    ]
    scripts = [
      "${path.root}/../common/scripts/base.sh",
      "${path.root}/scripts/install.sh",
      "${path.root}/../common/scripts/cleanup.sh",
    ]
  }

  post-processor "manifest" {
    output     = "${path.root}/packer-manifest.json"
    strip_path = true
  }
}
