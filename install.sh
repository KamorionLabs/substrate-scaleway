#!/usr/bin/env bash
# Installs (or upgrades) Agent Substrate on a Kapsule cluster.
#
# ate-setup, Substrate's own installer, knows GKE and kind only. This script
# runs it in kind mode, from a checkout of the pinned release where the kind
# overlay and the cordon component are replaced by ../overlay (see the README),
# with the published images of that release.
#
# Prerequisites, from ./terraform: the Substrate node pool, the namespace
# ate-system with the Secret substrate-snapshot-s3, the snapshot bucket and
# the pool reservation policy.
#
# Usage:
#   ./install.sh --context <kube context> \
#                --bucket <terraform output snapshot_bucket> \
#                [--postgres-secret substrate-postgres] \
#                [--bootstrap-owners PRINCIPAL[,PRINCIPAL...]] \
#                [--ingress-allowed-spiffe-ids ID[,ID...]] \
#                [--credential-providers JSON] [--actor-jwt-issuer URL] \
#                [--only atenet] [--render-only]
#
# --postgres-secret NAME: use an external PostgreSQL instead of the bundled
# one. NAME is a Secret of ate-system holding
# ATE_API_POSTGRES_OWNER_CONNECTION_STRING,
# ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING and server-ca.pem (the
# terraform module creates it with var.rdb, with the database, its users and
# their grants).
# The values go to ate-setup through its environment and a temporary file,
# never on the command line nor on screen.
#
# --bootstrap-owners: global owners of ate-api-server, e.g.
# system:serviceaccount:ate-operators:jean. Without it, ate-setup makes the
# shared ate-system/ate-client ServiceAccount the owner: anyone who can mint
# a token for it owns the install.
#
# --credential-providers: the egress gateway's credential providers, as
# ate-setup's --credential-provider JSON. Default: the bundled Kubernetes
# Secrets provider. Example with an external one:
#   '[{"name":"k8s.io"},{"name":"1password.com","address":"op-credential-provider.ate-system.svc:50051"}]'
#
# --actor-jwt-issuer URL: the issuer of actor JWTs, served publicly for
# relying parties outside the cluster (docs/guides/actor-jwt-federation.md).
# Default: Substrate's in-cluster issuer.
#
# --only atenet: redeploy only the network dataplane (router and egress
# gateway), e.g. after changing --credential-providers. Pass the same
# --credential-providers and --ingress-allowed-spiffe-ids as the full install.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=substrate.version
source "${here}/substrate.version"

context="" bucket="" ingress_ids="" postgres_secret="" bootstrap_owners="" render_only=false
credential_providers='{"name":"k8s.io"}' only="" actor_jwt_issuer=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) context="$2"; shift 2 ;;
    --bucket) bucket="$2"; shift 2 ;;
    --ingress-allowed-spiffe-ids) ingress_ids="$2"; shift 2 ;;
    --postgres-secret) postgres_secret="$2"; shift 2 ;;
    --bootstrap-owners) bootstrap_owners="$2"; shift 2 ;;
    --credential-providers) credential_providers="$2"; shift 2 ;;
    --only) only="$2"; shift 2 ;;
    --actor-jwt-issuer) actor_jwt_issuer="$2"; shift 2 ;;
    --render-only) render_only=true; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "${context}" && -n "${bucket}" ]] || { echo "--context and --bucket are required" >&2; exit 2; }
[[ -z "${only}" || "${only}" == atenet ]] || { echo "--only accepts atenet" >&2; exit 2; }

for tool in git go kubectl; do
  command -v "${tool}" >/dev/null || { echo "missing: ${tool}" >&2; exit 1; }
done

# Pinned checkout, reset on every run so that no overlay of an earlier run
# or version survives.
src="${XDG_CACHE_HOME:-${HOME}/.cache}/substrate-scaleway/${SUBSTRATE_VERSION}"
if [[ ! -d "${src}/.git" ]]; then
  git clone --quiet --depth 1 --branch "${SUBSTRATE_VERSION}" \
    https://github.com/agent-substrate/substrate.git "${src}"
fi
git -C "${src}" reset --quiet --hard
git -C "${src}" clean --quiet -fdx
actual="$(git -C "${src}" rev-parse HEAD)"
if [[ "${actual}" != "${SUBSTRATE_COMMIT}" ]]; then
  echo "tag ${SUBSTRATE_VERSION} names ${actual}, expected ${SUBSTRATE_COMMIT}: refusing" >&2
  exit 1
fi
cp -R "${here}/overlay/." "${src}/"

# Render every piece the overlay touches, so a release that moved them fails
# here, before the cluster is touched.
ate="${src}/manifests/ate-install"
render() { kubectl kustomize --load-restrictor LoadRestrictionsNone "$1" >/dev/null || { echo "render failed: $1" >&2; exit 1; }; }
render "${ate}/kind"
render "${ate}/kind/postgres"
if [[ "${render_only}" == true ]]; then
  kubectl kustomize --load-restrictor LoadRestrictionsNone "${ate}/kind"
  exit 0
fi

# ate-setup --kind checks that Docker answers, though it builds and runs
# nothing locally with --image-repo.
docker info >/dev/null 2>&1 || { echo "ate-setup --kind needs a running Docker (docker info)" >&2; exit 1; }

kubectl get secret substrate-snapshot-s3 -n ate-system --context="${context}" >/dev/null \
  || { echo "Secret ate-system/substrate-snapshot-s3 missing: apply ./terraform first" >&2; exit 1; }

args=(
  deploy "${only:-ate-system}"
  --kind
  --context="${context}"
  --cordon-system-infra-components
  --image-repo=ghcr.io/agent-substrate/substrate
  --image-tag="${SUBSTRATE_VERSION}"
  --storage-bucket-name="${bucket}"
  # The S3 backend reads the bucket from a gs://-style location
  # (agent-substrate/substrate#1782).
  --snapshot-location="gs://${bucket}/"
  --credential-provider="${credential_providers}"
  --rollout-timeout=10m
)
[[ -z "${only}" ]] && args+=(--sandbox-classes=gvisor)
[[ -n "${ingress_ids}" ]] && args+=(--ingress-allowed-spiffe-ids="${ingress_ids}")
[[ -n "${actor_jwt_issuer}" ]] && args+=(--actor-jwt-issuer="${actor_jwt_issuer}")
[[ -n "${bootstrap_owners}" ]] && args+=(--ateapi-authz-bootstrap-owners="${bootstrap_owners}")

if [[ -n "${postgres_secret}" && -z "${only}" ]]; then
  secret_value() {
    local value
    value="$(kubectl get secret "${postgres_secret}" -n ate-system --context="${context}" \
      -o "jsonpath={.data.$1}")" || exit 1
    [[ -n "${value}" ]] || { echo "Secret ate-system/${postgres_secret} has no key $1" >&2; exit 1; }
    printf '%s' "${value}" | base64 -d
  }
  ATE_API_POSTGRES_OWNER_CONNECTION_STRING="$(secret_value ATE_API_POSTGRES_OWNER_CONNECTION_STRING)"
  ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING="$(secret_value ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING)"
  export ATE_API_POSTGRES_OWNER_CONNECTION_STRING ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING
  ca_file="$(mktemp)"
  trap 'rm -f "${ca_file}"' EXIT
  secret_value 'server-ca\.pem' > "${ca_file}"
  args+=(--ateapi-postgres-server-ca-file="${ca_file}")
fi

cd "${src}"
go run ./cmd/ate-setup "${args[@]}"
