locals {
  namespace         = "ate-system"
  system_namespaces = [local.namespace, "podcertificate-controller-system"]
  sandbox_class_key = "ate.dev/sandboxClass"
  s3_secret_name    = "substrate-snapshot-s3"
  s3_endpoint       = "https://s3.${var.region}.scw.cloud"
  scw_tags          = { for tag in var.tags : split(":", tag)[0] => split(":", tag)[1] }
}

# --- Node pool -------------------------------------------------------------
# Substrate's own convention: its controller adds a toleration for
# ate.dev/sandboxClass=<class>:NoSchedule to every worker pod, and atelet
# tolerates the key. Tags "taint=noprefix=" and "noprefix=" keep the key
# unprefixed (Kapsule prefixes k8s.scaleway.com/ otherwise). Such a taint or
# label stays on the nodes when removed from the pool: replace the nodes.
# ate.dev/workloadType=ate-postgres only satisfies a pre-check of
# ate-setup --cordon-system-infra-components.
resource "scaleway_k8s_pool" "substrate" {
  count = var.pool == null ? 0 : 1

  cluster_id             = var.pool.cluster_id
  name                   = "${var.name}-substrate"
  zone                   = var.pool.zone
  node_type              = var.pool.node_type
  size                   = var.pool.min_size
  min_size               = var.pool.min_size
  max_size               = var.pool.max_size
  autoscaling            = true
  autohealing            = true
  public_ip_disabled     = var.pool.public_ip_disabled
  root_volume_size_in_gb = var.pool.root_volume_size_in_gb

  upgrade_policy {
    max_surge       = 1
    max_unavailable = 1
  }

  tags = concat(var.tags, [
    "taint=noprefix=${local.sandbox_class_key}=gvisor:NoSchedule",
    "noprefix=${local.sandbox_class_key}=gvisor",
    "noprefix=ate.dev/workloadType=ate-postgres",
  ])
}

# --- Snapshot storage ------------------------------------------------------
# A project of its own: Object Storage IAM rules are project-wide, so the key
# reaches this bucket only. On S3 Substrate has no per-actor credential yet
# (agent-substrate/substrate#4126): every atelet holds this key.
resource "scaleway_account_project" "substrate" {
  name        = "${var.name}-substrate"
  description = "Agent Substrate snapshots (bucket ${var.name}-substrate-snapshots only)"
}

resource "scaleway_object_bucket" "snapshots" {
  name       = "${var.name}-substrate-snapshots"
  project_id = scaleway_account_project.substrate.id
  region     = var.region

  lifecycle_rule {
    id                                     = "abort-incomplete-uploads"
    enabled                                = true
    abort_incomplete_multipart_upload_days = 1
  }

  tags = local.scw_tags
}

resource "scaleway_object_bucket_acl" "snapshots" {
  bucket     = scaleway_object_bucket.snapshots.name
  project_id = scaleway_account_project.substrate.id
  acl        = "private"
}

resource "scaleway_iam_application" "snapshots" {
  name        = "${var.name}-substrate-snapshots"
  description = "Object Storage R/W on the Substrate project, used by atelet and ate-api-server"
}

resource "scaleway_iam_policy" "snapshots" {
  name           = "${var.name}-substrate-snapshots-policy"
  application_id = scaleway_iam_application.snapshots.id

  rule {
    project_ids = [scaleway_account_project.substrate.id]
    permission_set_names = [
      "ObjectStorageBucketsRead",
      "ObjectStorageReadOnly",
      "ObjectStorageObjectsWrite",
      "ObjectStorageObjectsDelete",
    ]
  }
}

resource "scaleway_iam_api_key" "snapshots" {
  application_id     = scaleway_iam_application.snapshots.id
  default_project_id = scaleway_account_project.substrate.id
  description        = "Agent Substrate snapshot key (Secret ate-system/${local.s3_secret_name})"
}

# --- Namespace and Secret read by the overlay -------------------------------
# Created before install.sh, which reads the Secret. ate-setup then applies
# its own Namespace manifest, which leaves these labels alone. Privileged:
# atelet runs privileged with hostPath mounts.
resource "kubernetes_namespace_v1" "ate_system" {
  metadata {
    name = local.namespace
    labels = {
      "app.kubernetes.io/managed-by"       = "terraform"
      "pod-security.kubernetes.io/enforce" = "privileged"
    }
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "kubernetes_secret_v1" "snapshot_s3" {
  metadata {
    name      = local.s3_secret_name
    namespace = kubernetes_namespace_v1.ate_system.metadata[0].name
  }

  data = {
    AWS_REGION            = var.region
    AWS_ENDPOINT_URL      = local.s3_endpoint
    AWS_ACCESS_KEY_ID     = scaleway_iam_api_key.snapshots.access_key
    AWS_SECRET_ACCESS_KEY = scaleway_iam_api_key.snapshots.secret_key
  }
}

# --- Pool reservation --------------------------------------------------------
# A pod tolerating ate.dev/sandboxClass must run in a Substrate system
# namespace or a namespace labeled <workers_namespace_label>=true, and select
# the pool. matchConditions keep every other pod out of the evaluation.
resource "kubernetes_manifest" "pool_policy" {
  manifest = {
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicy"
    metadata   = { name = "substrate-pool-reservation" }
    spec = {
      failurePolicy = "Fail"
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
        }]
      }
      matchConditions = [{
        name       = "tolerates-sandbox-class"
        expression = "has(object.spec.tolerations) && object.spec.tolerations.exists(t, has(t.key) && t.key == ${jsonencode(local.sandbox_class_key)})"
      }]
      validations = [
        {
          expression = "namespaceObject.metadata.name in ${jsonencode(local.system_namespaces)} || (has(namespaceObject.metadata.labels) && ${jsonencode(var.workers_namespace_label)} in namespaceObject.metadata.labels && namespaceObject.metadata.labels[${jsonencode(var.workers_namespace_label)}] == 'true')"
          message    = "The Substrate node pool is reserved: a pod tolerating ${local.sandbox_class_key} must run in ${join(", ", local.system_namespaces)} or in a namespace labeled ${var.workers_namespace_label}=true."
        },
        {
          expression = "has(object.spec.nodeSelector) && ${jsonencode(local.sandbox_class_key)} in object.spec.nodeSelector"
          message    = "A pod tolerating ${local.sandbox_class_key} must select the Substrate pool with nodeSelector ${local.sandbox_class_key} (WorkerPool template.nodeSelector)."
        },
      ]
    }
  }
}

resource "kubernetes_manifest" "pool_policy_binding" {
  manifest = {
    apiVersion = "admissionregistration.k8s.io/v1"
    kind       = "ValidatingAdmissionPolicyBinding"
    metadata   = { name = "substrate-pool-reservation" }
    spec = {
      policyName        = kubernetes_manifest.pool_policy.manifest.metadata.name
      validationActions = ["Deny"]
      matchResources = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "NotIn"
            values   = ["kube-system"]
          }]
        }
      }
    }
  }
}

# --- Operators ---------------------------------------------------------------
# Identities for --bootstrap-owners instead of the shared ate-client. A token:
#   kubectl create token <name> -n ate-operators --audience api.ate-system.svc
resource "kubernetes_namespace_v1" "operators" {
  count = length(var.operators) > 0 ? 1 : 0

  metadata {
    name = "ate-operators"
    labels = {
      "app.kubernetes.io/managed-by"       = "terraform"
      "pod-security.kubernetes.io/enforce" = "restricted"
    }
  }
}

resource "kubernetes_service_account_v1" "operator" {
  for_each = toset(var.operators)

  metadata {
    name      = each.value
    namespace = kubernetes_namespace_v1.operators[0].metadata[0].name
  }

  automount_service_account_token = false
}
