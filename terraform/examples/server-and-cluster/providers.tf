terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.10, < 7.0"
    }
  }
}

# Both modules use this provider. Credentials come from the environment, for
# example from AWS_PROFILE.
provider "aws" {
  region = var.region
}
