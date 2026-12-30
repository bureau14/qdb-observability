terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # The module sets the lower bound only. A root also needs an upper one,
      # because a new major release can break it.
      version = ">= 6.10, < 7.0"
    }
  }
}

# Credentials come from the environment, for example from AWS_PROFILE.
provider "aws" {
  region = var.region
}
