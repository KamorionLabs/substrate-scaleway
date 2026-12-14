output "snapshot_bucket" {
  description = "install.sh --bucket"
  value       = scaleway_object_bucket.snapshots.name
}

output "bootstrap_owners" {
  description = "install.sh --bootstrap-owners (empty without operators)"
  value       = join(",", [for sa in kubernetes_service_account_v1.operator : "system:serviceaccount:${sa.metadata[0].namespace}:${sa.metadata[0].name}"])
}

output "postgres_secret" {
  description = "install.sh --postgres-secret (null without var.rdb)"
  value       = var.rdb == null ? null : kubernetes_secret_v1.postgres[0].metadata[0].name
}

output "workers_namespace_label" {
  description = "Label (value \"true\") a namespace needs to run Substrate workers"
  value       = var.workers_namespace_label
}

output "pool_id" {
  description = "ID of the node pool created here, or null"
  value       = var.pool == null ? null : scaleway_k8s_pool.substrate[0].id
}
