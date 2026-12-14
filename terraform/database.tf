# Substrate's database on an existing Scaleway RDB instance (var.rdb),
# instead of the PostgreSQL ate-setup bundles: a database of its own and two
# non-admin users. Tested on PostgreSQL 16.
#
# - substrate_owner: owns the schema, runs the migrations of ate-api-server.
# - substrate_readwrite: every query of ate-api-server; cannot create objects.
# Their names are Substrate's default role names (files/grants.sql explains
# why the users are their own roles), so no role setting is passed to
# ate-setup.

locals {
  db_name = "substrate"
  db_users = {
    owner     = "substrate_owner"
    readwrite = "substrate_readwrite"
  }
  db_schema = "substrate"

  # Path where ate-api-server mounts the server CA ate-setup publishes
  # (ate-api-server-postgres-server-ca). The grants Job mounts it there too.
  db_ca_path = "/run/postgres-server-ca/server-ca.pem"

  # verify-ca: the certificate of the RDB is checked against its CA; the host
  # is a private IP, which the certificate does not name (verify-full would
  # fail). Two replicas of ate-api-server: 2 x (8 read/write + 2 owner + 3
  # watch + 1 readiness) = 28 connections at most, of the instance's 150.
  db_dsn = var.rdb == null ? {} : { for k, user in local.db_users : k => format(
    "postgresql://%s:%s@%s:5432/%s?sslmode=verify-ca&sslrootcert=%s%s",
    user, random_password.db[k].result, var.rdb.private_ip, local.db_name, local.db_ca_path,
    k == "readwrite" ? "&pool_max_conns=8" : "",
  ) }
}

resource "random_password" "db" {
  for_each         = var.rdb == null ? {} : local.db_users
  length           = 32
  special          = true
  override_special = "-_.~"
}

resource "scaleway_rdb_database" "substrate" {
  count       = var.rdb == null ? 0 : 1
  instance_id = var.rdb.instance_id
  name        = local.db_name
}

resource "scaleway_rdb_user" "substrate" {
  for_each    = var.rdb == null ? {} : local.db_users
  instance_id = var.rdb.instance_id
  name        = each.value
  password    = random_password.db[each.key].result
  is_admin    = false
}

# owner: ALL on the database, which includes CREATE (the schema). readwrite:
# CONNECT; its rights inside the schema come from files/grants.sql.
resource "scaleway_rdb_privilege" "substrate" {
  for_each      = var.rdb == null ? {} : local.db_users
  instance_id   = var.rdb.instance_id
  database_name = scaleway_rdb_database.substrate[0].name
  user_name     = scaleway_rdb_user.substrate[each.key].name
  permission    = each.key == "owner" ? "all" : "readwrite"

  # Once files/grants.sql has granted substrate_readwrite its rights in the
  # substrate schema, Scaleway reports that user's permission as "custom".
  # Setting "readwrite" back would let Scaleway rewrite those grants.
  lifecycle {
    ignore_changes = [permission]
  }
}

# Read by install.sh (--postgres-secret), which hands
# the connection strings and the CA to ate-setup without printing them.
# ate-setup then writes them into its own Secrets of ate-system.
resource "kubernetes_secret_v1" "postgres" {
  count = var.rdb == null ? 0 : 1

  metadata {
    name      = "substrate-postgres"
    namespace = kubernetes_namespace_v1.ate_system.metadata[0].name
  }

  data = {
    ATE_API_POSTGRES_OWNER_CONNECTION_STRING      = local.db_dsn["owner"]
    ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING = local.db_dsn["readwrite"]
    "server-ca.pem"                               = var.rdb.ca_pem
  }

  depends_on = [scaleway_rdb_privilege.substrate]
}

resource "kubernetes_config_map_v1" "grants" {
  count = var.rdb == null ? 0 : 1

  metadata {
    name      = "substrate-postgres-grants"
    namespace = kubernetes_namespace_v1.ate_system.metadata[0].name
  }

  data = {
    "grants.sql" = file("${path.module}/files/grants.sql")
  }
}

# Runs files/grants.sql once as the owner login, from inside the cluster: the
# RDB instance is reachable on the Private Network only. Named after the
# script's hash, so a change of the script runs a new Job. Idempotent.
resource "kubernetes_job_v1" "grants" {
  count = var.rdb == null ? 0 : 1

  metadata {
    name      = "substrate-postgres-grants-${substr(sha256(file("${path.module}/files/grants.sql")), 0, 8)}"
    namespace = kubernetes_namespace_v1.ate_system.metadata[0].name
  }

  spec {
    backoff_limit = 3

    template {
      metadata {}

      spec {
        restart_policy = "Never"

        security_context {
          run_as_non_root = true
          run_as_user     = 70 # postgres user of the alpine image
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "psql"
          image = "postgres:16-alpine"
          # The connection string as psql's database argument, which libpq
          # expands as a URI. Never echoed.
          command = ["sh", "-c", "exec psql -X -q \"$DSN\" -f /sql/grants.sql"]

          env {
            name = "DSN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.postgres[0].metadata[0].name
                key  = "ATE_API_POSTGRES_OWNER_CONNECTION_STRING"
              }
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "sql"
            mount_path = "/sql"
            read_only  = true
          }
          volume_mount {
            name       = "ca"
            mount_path = dirname(local.db_ca_path)
            read_only  = true
          }
        }

        volume {
          name = "sql"
          config_map {
            name = kubernetes_config_map_v1.grants[0].metadata[0].name
          }
        }
        volume {
          name = "ca"
          secret {
            secret_name = kubernetes_secret_v1.postgres[0].metadata[0].name
            items {
              key  = "server-ca.pem"
              path = basename(local.db_ca_path)
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "5m"
  }
}
