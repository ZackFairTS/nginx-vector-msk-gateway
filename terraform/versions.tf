terraform {
  # 1.11 起才有 write-only 参数：SCRAM 密码靠它不进状态文件
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }

  # 状态文件默认放在本目录（terraform.tfstate）。多人协作时换成远端存储，例如：
  # backend "s3" {
  #   bucket       = "<存状态文件的桶>"
  #   key          = "event-gateway/terraform.tfstate"
  #   region       = "ap-northeast-1"
  #   use_lockfile = true
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = { Project = var.name }
  }
}
