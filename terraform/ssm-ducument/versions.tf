terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.30"
    }
  }

  # Use your usual remote state, e.g.:
  # backend "s3" {
  #   bucket = "<state-bucket>"
  #   key    = "mssql-automation/ssm-document.tfstate"
  #   region = "<region>"
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = var.tags
  }
}
