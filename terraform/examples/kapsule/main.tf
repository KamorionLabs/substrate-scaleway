# Minimal use: a Substrate pool in an existing Kapsule cluster (>= 1.37),
# snapshots on Object Storage, PostgreSQL on an existing RDB instance.
terraform {
  required_providers {
    scaleway   = { source = "scaleway/scaleway" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}

provider "scaleway" {
  region = "fr-par"
}

variable "cluster_id" {
  type = string
}

variable "rdb_instance_id" {
  type = string
}

data "scaleway_k8s_cluster" "this" {
  cluster_id = var.cluster_id
}

data "scaleway_rdb_instance" "this" {
  instance_id = var.rdb_instance_id
}

provider "kubernetes" {
  host                   = data.scaleway_k8s_cluster.this.kubeconfig[0].host
  token                  = data.scaleway_k8s_cluster.this.kubeconfig[0].token
  cluster_ca_certificate = base64decode(data.scaleway_k8s_cluster.this.kubeconfig[0].cluster_ca_certificate)
}

module "substrate" {
  source = "../.."

  name = "mycluster"
  pool = {
    cluster_id = var.cluster_id
    zone       = "fr-par-2"
  }
  operators = ["alice", "bob"]
  rdb = {
    instance_id = var.rdb_instance_id
    private_ip  = data.scaleway_rdb_instance.this.private_ip[0].address
    ca_pem      = data.scaleway_rdb_instance.this.certificate
  }
}

output "install" {
  value = "./install.sh --context <ctx> --bucket ${module.substrate.snapshot_bucket} --postgres-secret ${module.substrate.postgres_secret} --bootstrap-owners ${module.substrate.bootstrap_owners}"
}
