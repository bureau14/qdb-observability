# There is no provider block, so that a root can call this directory as a
# module. Run as a root itself, it takes the region and the credentials from the
# environment.
terraform {
  required_version = ">= 1.6, < 2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.10, < 7.0"
    }
  }
}
