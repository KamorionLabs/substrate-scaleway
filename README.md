# substrate-scaleway

Run [Agent Substrate](https://github.com/agent-substrate/substrate) on
**Scaleway Kapsule**: gVisor sandboxes on a dedicated node pool, actor
snapshots on Scaleway Object Storage, and optionally its database on a
Scaleway RDB PostgreSQL instance.

Substrate's installer (`ate-setup`) knows two profiles, GKE and kind
([agent-substrate/substrate#1782](https://github.com/agent-substrate/substrate/issues/1782)).
This repository is a provider repository in the spirit of
[substrate-gke](https://github.com/ai-on-gke/substrate-gke):

- `terraform/` creates what the cluster needs around Substrate;
- `install.sh` runs `ate-setup` in kind mode, the S3 path, from a pinned
  release checkout where two directories are replaced by `overlay/`.

| Replaced in the checkout | Why |
|---|---|
| `manifests/ate-install/kind/` | Snapshots on Object Storage (Secret `substrate-snapshot-s3`) instead of in-cluster rustfs; atelet without GKE's kubelet credential-provider host paths ([#2669](https://github.com/agent-substrate/substrate/issues/2669)); no in-cluster OpenTelemetry collector or Prometheus; bundled PostgreSQL resized. |
| `manifests/ate-install/components/cordon-system-infra-components/` | Every Substrate workload (control plane, PostgreSQL, atelet) pinned to the `ate.dev/sandboxClass=gvisor` pool. |

Tested with Substrate v1.0.1 on Kapsule 1.37 (Cilium, PRO2-XS nodes) and RDB
PostgreSQL 16.

## Requirements

- A Kapsule cluster on Kubernetes **1.37 or later** (`PodCertificateRequest`
  and `ClusterTrustBundle` served in `certificates.k8s.io/v1`).
- `go`, `git`, `kubectl`, and a running Docker: `ate-setup --kind` checks
  `docker info`, although it builds and runs nothing locally here.

## 1. Terraform

```hcl
module "substrate" {
  source = "github.com/KamorionLabs/substrate-scaleway//terraform"

  name      = "mycluster"
  pool      = { cluster_id = "<cluster id>", zone = "fr-par-2" }
  operators = ["alice", "bob"]
  rdb       = { instance_id = "...", private_ip = "...", ca_pem = "..." } # optional
}
```

See [`terraform/examples/kapsule`](terraform/examples/kapsule). The module
creates:

| Resource | Role |
|---|---|
| Node pool (optional) | Taint `ate.dev/sandboxClass=gvisor:NoSchedule`, labels `ate.dev/sandboxClass=gvisor` and `ate.dev/workloadType=ate-postgres` (the latter only for an `ate-setup` pre-check). Set `pool = null` to bring your own pool with these. |
| Project, bucket, IAM key | Snapshot bucket in a Scaleway project of its own, so that the key reaches nothing else. |
| `ate-system` namespace, Secret `substrate-snapshot-s3` | Region, endpoint and key, read by the overlay. |
| ValidatingAdmissionPolicy `substrate-pool-reservation` | A pod tolerating the taint must run in a Substrate namespace, or one labeled `substrate.ate.dev/workers=true`, and must select the pool. atelet runs privileged with hostPath mounts: it never lands on other nodes. |
| `ate-operators` ServiceAccounts (optional) | Bootstrap owners, instead of the shared `ate-system/ate-client`. |
| RDB database, users, grants Job, Secret `substrate-postgres` (optional) | Database `substrate`, non-admin users `substrate_owner` and `substrate_readwrite` that are their own roles (no `CREATEROLE` needed), schema and grants after upstream's `setup.sql`, DSNs with `sslmode=verify-ca`. |

## 2. Install or upgrade

```bash
./install.sh --context <kube context> \
  --bucket <module output snapshot_bucket> \
  --postgres-secret substrate-postgres \
  --bootstrap-owners <module output bootstrap_owners> \
  --ingress-allowed-spiffe-ids spiffe://cluster.local/ns/ate-system/sa/atenet-client

./install.sh ... --render-only   # render the manifests, touch nothing
```

### Credential providers

`--credential-providers` sets the egress gateway's credential providers, as
`ate-setup`'s `--credential-provider` JSON (default: the bundled Kubernetes
Secrets provider). To add an external one, such as
[credprovider-1password](https://github.com/KamorionLabs/credprovider-1password),
redeploy only the network dataplane:

```bash
./install.sh --context <kube context> --bucket <snapshot bucket> --only atenet \
  --ingress-allowed-spiffe-ids spiffe://cluster.local/ns/ate-system/sa/atenet-client \
  --credential-providers '[{"name":"k8s.io"},{"name":"1password.com","address":"op-credential-provider.ate-system.svc:50051"}]'
```

### Public actor JWT issuer

To let relying parties outside the cluster (cloud workload identity
federation) trust actor JWTs, serve the issuer's discovery document and key
set publicly (upstream `docs/guides/actor-jwt-federation.md`), then install
with `--actor-jwt-issuer https://<public host>`.

Pass the same `--ingress-allowed-spiffe-ids`, `--credential-providers` and
`--actor-jwt-issuer` to every later run, full install included: `ate-setup` renders the router and
the gateway from these flags, and drops what is not passed.

The release comes from `substrate.version`: its tag and the commit the tag
must name, checked before anything is applied. To upgrade, read the release
notes for changes to `manifests/ate-install/kind` and to the cordon
component, update both values, run `--render-only`, then install.

`--postgres-secret` hands the connection strings and the server CA to
`ate-setup` through its environment and a temporary file, never on the
command line. Moving an install from the bundled PostgreSQL to an external
one migrates no data, and `ate-setup` leaves the old StatefulSet in place:
remove it by hand.

## 3. Use it

```bash
kubectl create token alice -n ate-operators --audience api.ate-system.svc --duration=8h > alice.token
kubectl ate --token-file alice.token get atespaces
```

### People: sign in with your identity provider

ServiceAccount tokens are fine for the bootstrap owners; day to day, let
people use their own identity. With Microsoft Entra ID:

1. Register an application with an exposed scope (`api://agent-substrate/access_as_user`),
   access tokens v2, **assignment required**, and Azure CLI
   (`04b07795-8ddb-461a-bbee-02f9e1bf7b46`) pre-authorized for the scope.
2. Add a provider to the ConfigMap `ate-system/ate-api-authentication`
   (`issuer: https://login.microsoftonline.com/<tenant>/v2.0`,
   `audiences: [<application client id>]`) and restart `ate-api-server`.
3. Each person gets a token, and an owner grants their `sub` in an access
   policy (`kubectl ate create access-policy --global`, member `user:<sub>`):

```bash
az account get-access-token --scope api://agent-substrate/access_as_user --query accessToken -o tsv > me.token
kubectl ate --token-file me.token get atespaces   # PermissionDenied names your principal until granted
```

Entra's `sub` is opaque and specific to the user and the application, so it
cannot collide with a Kubernetes principal.

Workers: a namespace running `WorkerPool`s needs the label
`substrate.ate.dev/workers=true`, and each `WorkerPool` needs
`template.nodeSelector: {ate.dev/sandboxClass: gvisor}`. See
[`examples/python-counter`](examples/python-counter): a stateful actor with no
image to build, suspended and resumed on another worker in about 0.5 s with
memory, root filesystem and volume state intact.

## Known limits

- **One S3 key for every snapshot**: Substrate has no per-actor credential on
  S3 yet ([#4126](https://github.com/agent-substrate/substrate/issues/4126)),
  so every atelet holds it.
- **Public worker images only**: no kubelet image credential provider.
- **Scaleway multipart limit**: 1,000 parts per object; watch large memory
  snapshots.
- `ate-setup delete --kind` deletes the `ate-system` namespace, Terraform's
  Secrets included: re-apply Terraform before reinstalling.
- Not every `ate-setup` feature goes through this path: microVM classes,
  the demos and benchmarks (they act as `ate-client`) are untested.

## License

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).
