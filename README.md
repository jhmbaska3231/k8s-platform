# k8s-platform

everything that runs inside the kubernetes cluster built by the companion repo [infra](https://github.com/jhmbaska3231/infra): ingress, storage, certificates, secrets, monitoring and alerting, highly available postgresql database with continuous backups, and the app itself (tuition-app)

argo cd installs all of it and keeps the cluster in sync with this repo: every change is a commit, and anything changed manually in the cluster is put back. `bootstrap.sh` only does what cannot come from git (the sealing key, argo cd's read only repo key, argo cd itself) and then hands over to argo cd, which installs everything else in the right order, from pinned versions

## what gets installed

| wave | component | version | what it does |
|---|---|---|---|
| bootstrap | argo cd | chart 10.20.14 (argo cd v3.6.7) | installs everything below from this repo, keeps it in sync, and manages its own upgrades afterwards |
| -10 | namespaces | | creates namespaces with pod security levels (`tuition`, `cnpg-system` and `argocd` enforce `restricted`) |
| 0 | sealed secrets | chart 2.22.0 | decrypts the encrypted secrets committed in this repo, using a key kept off the repo |
| 1 | metallb | chart 0.16.2 | gives traefik a fixed ip, 192.168.100.221, that the host forwards public 80/443 to |
| 1 | cert-manager | chart v1.21.3 | let's encrypt certificates (http01) |
| 1 | longhorn | chart 1.13.0 | replicated block storage on the workers, daily snapshots and backups to s3 |
| 3 | traefik | chart 43.3.1 | ingress controller, 2 replicas, http to https redirect |
| 3 | kube-prometheus-stack | chart 96.2.1 | prometheus, grafana and alertmanager, with alerts emailed through gmail |
| 4, 5 | cloudnativepg + barman cloud plugin | charts 0.30.0 (operator 1.31.0) and 0.9.0 (plugin v0.16.0) | runs postgresql as a primary plus a synchronous standby, with automatic failover and backups to s3 |
| 10 | tuition-app | backend v1.0.8, frontend v1.0.3 | the web app, its database cluster, backups and drills |

each component's extra manifests (address pool, issuers, storage classes, alert rules) follow in the wave after its chart. argo cd waits for each wave to be healthy before starting the next

## repo layout

```
bootstrap.sh                     loads the two keys, installs argo cd, hands over (run on the server)
argocd/
  values.yaml                    argo cd's own settings
  root.yaml                      the root application, which creates every application in apps/
  apps/                          one argo cd application per component, with its sync wave
infrastructure/
  00-namespaces/ ... 07-cloudnative-pg/   one folder per platform component: helm values + manifests
apps/tuition-app/
  base/                          the app: backend, frontend, ingress, network policies
    cnpg/                        the postgresql cluster, its s3 store, scheduled backup, network policy
    backup/                      nightly pg_dump, both monthly drills, restore and list jobs
  overlays/production/           image tags and the app's sealed secrets
images/postgres-backup/          dockerfile for the backup toolbox image (pg client, aws cli, kubectl, curl)
```

## how data is protected

| what | how often | kept | where |
|---|---|---|---|
| postgresql wal (every change) | continuously | 14 days | `s3://tuition-cnpg-backups/<servername>/`, the folder named by `serverName` in `apps/tuition-app/base/cnpg/cluster.yaml` |
| postgresql base backup | daily, 01:00 sgt | 14 days | same bucket |
| logical dump (pg_dump) | nightly, 02:00 sgt | 10 days | `s3://tuition-db-backups/postgres-backups/` |
| longhorn volume backups (monitoring data) | daily | 7 per volume | `s3://tuition-longhorn-backup/` |
| restore drill: pg_dump | 1st of each month, 03:00 sgt | emailed report | |
| restore drill: cnpg recovery from s3 | 2nd of each month, 03:00 sgt | emailed report | |

any moment in the last 14 days can be restored. alerts fire if a backup goes stale, wal archiving fails, or a drill has not passed in 35 days

## common commands

all of these run on the server, from `~/k8s-platform`

```bash
# fresh cluster: install everything (needs ~/.secrets/sealed-secrets and ~/.secrets/argocd/repo-key)
./bootstrap.sh

# check that all applications match git and are running properly
argocd app list
argocd app diff tuition-app   # show differences between git and the cluster if an application is out of sync

# apply a commit now instead of within 3 minutes
argocd app get root --refresh

# pause automatic sync for maintenance: pause root before child otherwise root restores the child's automatic sync
argocd app set root --sync-policy none
argocd app set tuition-app --sync-policy none
# resume: root restores every child's sync settings from git
argocd app set root --sync-policy automated --auto-prune --self-heal

# quick health check
kubectl -n tuition get cluster tuition-db
kubectl get pods -A | grep -vE 'Running|Completed'
```

changes are made on the dev vm, committed and pushed. argo cd applies them within 3 minutes, and puts back anything git defines that is changed manually in the cluster. the argo cd ui is reached through an ssh tunnel and `kubectl -n argocd port-forward svc/argocd-server 8080:80`

## secrets

every secret in this repo is a sealed secret: encrypted, safe to commit, and only readable inside this cluster, bound to its namespace and name. the private sealing key is never committed. it is kept in a password manager and in `~/.secrets/sealed-secrets/` on the server and the dev vm, and `bootstrap.sh` loads it before the controller starts, so the committed files decrypt on every rebuild. argo cd reads this repo with its own read only deploy key, kept in `~/.secrets/argocd/` on the server and in the password manager, and also loaded by `bootstrap.sh`. the database's own password and tls certificates are generated by cloudnativepg inside the cluster and are not in git at all
