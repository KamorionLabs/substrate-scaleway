# substrate-scaleway

Installe [Agent Substrate](https://github.com/agent-substrate/substrate) sur un
cluster **Scaleway Kapsule** (Kubernetes ≥ 1.37), runtime gVisor, snapshots sur
Object Storage.

L'installeur amont (`ate-setup`) ne connaît que GKE et kind
([#1782](https://github.com/agent-substrate/substrate/issues/1782)). Ce dépôt
le lance en mode kind (le chemin S3, générique une fois ses pièces de laptop
retirées) depuis un checkout de la release épinglée, où deux répertoires sont
remplacés par `overlay/` :

| Remplacé | Pourquoi |
|---|---|
| `manifests/ate-install/kind/` | Snapshots sur Object Storage (Secret `substrate-snapshot-s3`) au lieu de rustfs ; sans les chemins de credential provider GKE d'`atelet` ([#2669](https://github.com/agent-substrate/substrate/issues/2669)) ; sans collecteur OTel ni Prometheus ; PostgreSQL embarqué redimensionné. |
| `manifests/ate-install/components/cordon-system-infra-components/` | Tout Substrate (plan de contrôle, PostgreSQL, `atelet`) épinglé sur le pool `ate.dev/sandboxClass=gvisor`. |

## Prérequis (terraform-scw-sharedhosting)

- `stacks/05-compute` : pool `substrate`, taint `ate.dev/sandboxClass=gvisor:NoSchedule`, labels `ate.dev/sandboxClass=gvisor` et `ate.dev/workloadType=ate-postgres`.
- `stacks/18-substrate` : namespace `ate-system`, Secret `substrate-snapshot-s3`, bucket de snapshots (projet Scaleway dédié), politique d'admission qui réserve le pool.
- Poste : `go`, `git`, `kubectl`, Docker démarré (`ate-setup --kind` vérifie `docker info`, sans rien construire).

## Installer / mettre à jour

```bash
./install.sh --context admin@sharedhosting-production \
             --bucket sharedhosting-production-substrate-snapshots
./install.sh ... --render-only   # rend les manifestes sans toucher au cluster
```

### PostgreSQL externe

`--postgres-secret substrate-postgres` installe Substrate sur une base
existante au lieu du PostgreSQL embarqué. Le Secret (namespace `ate-system`)
porte `ATE_API_POSTGRES_OWNER_CONNECTION_STRING`,
`ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING` (`sslmode=verify-ca`,
`sslrootcert=/run/postgres-server-ca/server-ca.pem`) et `server-ca.pem`.
La base, ses deux utilisateurs (`substrate_owner`, `substrate_readwrite`,
qui servent aussi de rôles : aucun droit admin requis) et le schéma
`substrate` doivent exister avant ; sur Scaleway RDB, le stack
`18-substrate` de terraform-scw-sharedhosting les crée. Passer du
PostgreSQL embarqué à une base externe ne migre aucune donnée, et
l'installeur ne supprime pas l'ancien StatefulSet : le retirer à la main.

La version vient de `substrate.version` (tag **et** commit attendu, vérifié).
Monter de version : lire les notes de release pour `manifests/ate-install/kind`
et le composant cordon, mettre à jour les deux valeurs, `--render-only`, puis
installer.

## Contrat pour les workers

Un namespace qui fait tourner des `WorkerPool` doit porter le label
`substrate.kamorion.cloud/workers=true`, et chaque `WorkerPool` doit poser
`template.nodeSelector: {ate.dev/sandboxClass: gvisor}`. La politique
`substrate-pool-reservation` refuse sinon les pods (un worker hors du pool
n'aurait pas d'`atelet`).

## Limites connues

- **Propriétaire par défaut** : sans `--ateapi-authz-bootstrap-owners`, le
  compte de service `ate-system/ate-client` est propriétaire global de
  l'installation. Le remplacer par les identités des opérateurs avant
  d'ouvrir l'accès.
- **Une seule clé S3 pour tous les snapshots** : sur S3, Substrate n'a pas
  encore de credential par acteur ([#4126](https://github.com/agent-substrate/substrate/issues/4126)).
  Chaque `atelet` la détient. Données d'essai seulement.
- **Images de workers publiques** : pas de credential provider kubelet.
- **Multipart Scaleway** : 1 000 parts au plus par objet. À surveiller sur
  les gros snapshots mémoire.
- `ate-setup delete --kind` supprime aussi le namespace `ate-system` et donc
  le Secret créé par Terraform : réappliquer `18-substrate` avant de réinstaller.
