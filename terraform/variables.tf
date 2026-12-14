variable "name" {
  description = "Prefix of the Scaleway resources (project, bucket, IAM application), e.g. mycluster-production."
  type        = string
}

variable "region" {
  description = "Scaleway region of the bucket and of the Object Storage endpoint."
  type        = string
  default     = "fr-par"
}

variable "tags" {
  description = "Scaleway tags, as key:value strings."
  type        = list(string)
  default     = []
}

variable "pool" {
  description = <<-EOT
    Node pool created for Substrate in an existing Kapsule cluster, or null to
    bring your own. A pool you bring must carry the taint
    ate.dev/sandboxClass=gvisor:NoSchedule and the labels
    ate.dev/sandboxClass=gvisor and ate.dev/workloadType=ate-postgres.
  EOT
  type = object({
    cluster_id             = string
    zone                   = string
    node_type              = optional(string, "PRO2-XS")
    min_size               = optional(number, 1)
    max_size               = optional(number, 2)
    root_volume_size_in_gb = optional(number, 100)
    public_ip_disabled     = optional(bool, true)
  })
  default = null
}

variable "workers_namespace_label" {
  description = "Namespace label (value \"true\") that allows a namespace to run Substrate workers on the pool."
  type        = string
  default     = "substrate.ate.dev/workers"
}

variable "operators" {
  description = "One ServiceAccount per operator in the ate-operators namespace, meant as bootstrap owners of ate-api-server (output bootstrap_owners). Empty to skip."
  type        = list(string)
  default     = []
}

variable "rdb" {
  description = <<-EOT
    Existing Scaleway RDB PostgreSQL instance to hold Substrate's database
    (install.sh --postgres-secret substrate-postgres), or null to keep the
    PostgreSQL ate-setup bundles. private_ip must be reachable from the pods;
    ca_pem is the instance's TLS certificate (data source scaleway_rdb_instance,
    attribute certificate).
  EOT
  type = object({
    instance_id = string
    private_ip  = string
    ca_pem      = string
  })
  default = null
}
