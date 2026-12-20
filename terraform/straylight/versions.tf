terraform {
  required_version = ">= 1.10, < 2.0"

  backend "s3" {
    key          = "straylight/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = { Project = var.name }
  }
}
