terraform {
  required_version = ">= 1.6"
  required_providers {
    scaleway = {
      source  = "scaleway/scaleway"
      version = ">= 2.84"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.33"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6"
    }
  }
}
