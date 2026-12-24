terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.10 is the first release in which aws_instance takes its primary
      # network interface from a primary_network_interface block.
      version = ">= 6.10"
    }
  }
}
