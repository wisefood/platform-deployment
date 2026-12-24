# WiseFood wf-prod: security and robustness plan (December 2026)

Follows the infrastructure audit of 24 Dec 2026 (findings IN-1 to IN-19, plus
AN-3/AN-4, GW-1/GW-9/GW-14 and FC-1 from the analytics, gateway and FoodChat
audits). The branch `fix/security-2026-12-24` fixes what can be fixed in this
repository. This document covers two things:

- **Part A**: how to apply that branch to wf-prod: prerequisites, order,
  checks, risks and rollback.
- **Part B**: the work that needs an operator decision, a change outside this
  repository, or a maintenance window, as step-by-step plans.

Conventions: every command names its cluster (`--context k8s-w`); the
namespace is `wf-prod`. `<...>` marks a value to fill in. No command here
prints a secret: values are generated or read straight into the place that
uses them.

```sh
K="kubectl --context k8s-w -n wf-prod"
```

---

## Part A: applying `fix/security-2026-12-24`

### What changes on the cluster

| Object | Change | Restarts pods |
|---|---|---|
| every Deployment, StatefulSet, the CronJob | memory/CPU requests, memory limits (IN-7) | yes |
| every Deployment and StatefulSet | startup, readiness and liveness probes (IN-8) | yes |
| every pod | `allowPrivilegeEscalation: false`, `RuntimeDefault` seccomp, capabilities dropped (only start-up ones kept for postgres, neo4j, nginx, minio), no service-account token; redis starts as uid 999 (IN-12) | yes |
| neo4j | explicit heap (1g initial, 2g max) and 2g page cache | yes |
| db, db-rw, neo4j, minio, elastic, redis, wait4x init containers | image pinned to the running digest, `IfNotPresent` (IN-11). Same build | yes (with the rest) |
| wisefood-api, foodchat | `foodchat-assertion-secret` reference no longer optional (FC-1/IN-5) | yes |
| wisefood-api, recipewrangler, foodscholar | new optional `RECIPEWRANGLER_ASSERTION_SECRET` / `FOODSCHOLAR_ASSERTION_SECRET` | yes |
| wisefood-api | `ANALYTICS_KEEP_FULL_IP=false` (AN-4) | yes |
| Ingress `wisefood` | keeps the UI paths only, 10m bodies, request buffering on | no |
| Ingresses `wisefood-rest`, `-rest-large`, `-dc`, `-dc-upload` (new) | /rest 2m; 8m for POST /rest/api/v1/images and the console's bulk recipe disable/enable; /dc 10m; /dc/api/v1/artifacts/upload 1100m streamed (IN-16, GW-1, AN-3) | no |
| Ingress `wisefood-internal-only` (new) | 403 from outside for `/rest/api/v1/analytics/internal/`, `/rest/api/v1/analytics/runtime-flags`, `/dc/api/v1/system/mtm`, and the docs, redoc and openapi.json of /rest and /dc (AN-11, DC-2, GW-14, DC-4) | no |
| wisefood-api | `API_DOCS_ENABLED=false`, `CORS_ORIGINS` = the app's own origin, `IMAGE_PREVIEW_ALLOW_ANONYMOUS=true` until the UI signs previews (wisefood-api#4) | yes |
| recipewrangler, foodscholar | readiness on `/ready` (RecipeWrangler-Backend#26) and `/health/ready` (foodscholar#3); liveness on `/health` and `/health/live`; FoodScholar `DEBUG=false`. **These routes exist only in those builds: deploy the image and its probes together** | yes |
| foodchat | Langfuse keys and address removed: the address does not resolve, and without it the SDK would default to Langfuse Cloud. In-code prompts are used | yes |
| data-catalog | `strategy: Recreate` (wisefood-data-api#1): old and new pods never overlap, so each deploy is a short /dc outage | yes |
| Ingress `kc-auth` (new) | 10 req/s per client on Keycloak's token and login-actions endpoints | no |
| Ingress `s3`, three PVCs | the repo now records the live values (600 s timeouts, expanded sizes). No change on the cluster | no |
| Role `sysinit` | only `create` secrets and `update` the five `kc-*-secret` (IN-19) | no |
| LimitRange `wisefood-defaults` (new) | default request and 2Gi limit for containers that set none | no (admission only) |
| PrometheusRule `wisefood-alerts` (new) | volume over 80% / 90%, container OOM-killed (IN-18) | no |
| Jobs `auth-init-job`, `db-init-job`, `es-init-job` | digests, resources, security context; es/db-init no longer use `sysinit` | **not applied** (see A.6) |

### A.0 Before you start

1. **Do not run an untargeted `tk apply` on wf-prod.** Three things in the
   render are not meant for a full apply today:
   - the three init Jobs (a Job's pod template is immutable, so the apply fails on them);
   - the `apisix-gw` component, which renders into an `apisix` namespace that does not exist and generates a new private key on every render;
   - the application images (next point).
   Every step below uses `-t` targets.
2. **Application images.** The repository still names `:latest` for
   wisefood-api, wisefood-ui and recipewrangler, while production runs
   hand-set tags. On 24 Dec these were `wisefood-api:f2d195e`,
   `wisefood-ui:01436fe` and `recipe-wrangler:ea67f34`. PR #3
   (`chore/pin-wf-prod-images`) pins them but is out of date
   (271bdc3 / 01436fe / 8f5355f). Before applying any of those three
   Deployments, bring PR #3 to the tags that are live **at that moment** and
   merge it; it merges cleanly with this branch. Then check:
   ```sh
   $K get deploy -o custom-columns=NAME:.metadata.name,IMAGES:.spec.template.spec.containers[*].image
   tk show environments/wf-prod --dangerous-allow-redirect -t 'deployment/.*' | grep 'image:'
   ```
   The two must agree, except for the wait4x and store digests this branch pins.
3. **`:latest` Deployments pull on restart.** data-catalog, foodscholar,
   foodchat and keycloak still use `:latest` with `imagePullPolicy: Always`,
   and this rollout restarts them. On 24 Dec each `latest` was the running
   build. Check again just before applying. A difference means the rollout
   would also deploy a new build:
   ```sh
   for r in data-catalog foodscholar foodchat keycloak; do
     echo "$r hub=$(curl -s https://hub.docker.com/v2/repositories/wisefood/$r/tags/latest | python3 -c 'import json,sys;print(json.load(sys.stdin)["digest"])')"
   done
   $K get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[0].imageID}{"\n"}{end}'
   ```
4. **Back up `db` first** (it has never been dumped, IN-6). A2 includes the command.

### A.1 Secrets (before any Deployment)

FoodChat's key is required now: without the Secret, the new wisefood-api and
FoodChat pods cannot start (the old pods keep serving, so a rollout stalls
rather than breaks). The two new keys are optional, but create them now so the
gateway and the backends pick them up as their new builds ship.

```sh
$K create secret generic foodchat-assertion-secret       --from-literal=password="$(openssl rand -hex 32)"
$K create secret generic recipewrangler-assertion-secret --from-literal=password="$(openssl rand -hex 32)"
$K create secret generic foodscholar-assertion-secret    --from-literal=password="$(openssl rand -hex 32)"
$K get secret foodchat-assertion-secret recipewrangler-assertion-secret foodscholar-assertion-secret   # names only
```

The value is generated inside the command and goes straight into the Secret.
It is never typed or shown, and never written to the repo or to `wf-prod.yaml`.
For new environments, `wisefoodctl.py secrets` now creates these keys itself
when the config says `"@@GENERATE@@"`.

Order once the Secrets exist: **gateway first, then the backends**. A gateway
that signs is harmless to a backend that does not check yet. A backend that
checks before the gateway signs would reject every request.

- **FoodChat:** its new build (foodchat#3) fails readiness without
  `foodchat-assertion-secret`, so the Secret must exist before that image
  rolls out; otherwise the rollout stalls on the old pod.
- **RecipeWrangler** (#26) verifies as soon as it starts with the Secret
  present. Roll it after the gateway build that signs (wisefood-api#4), or
  console writes get 401 (reads keep working).
- **FoodScholar** (#3) verifies as soon as it starts with the Secret present.
  FoodChat's questions to FoodScholar carry the gateway's assertion only
  through FoodChat's relay (foodchat#3). So roll FoodScholar after both the
  signing gateway and the relaying FoodChat, or FoodChat's member-scoped
  questions get 403. Quick rollback:
  `$K set env deploy/foodscholar FOODSCHOLAR_ASSERTION_SECRET-`, which turns
  verification off until the next apply.

### A.2 No-restart objects

```sh
# backup of db (Keycloak, platform, FoodChat) to the operator machine, before anything else
$K exec db-0 -- pg_dumpall -U postgres | gzip > wf-prod-db-$(date +%F).sql.gz

tk apply environments/wf-prod -t role/sysinit -t limitrange/wisefood-defaults \
  -t prometheusrule/wisefood-alerts -t ingress/s3 -t 'persistentvolumeclaim/.*'
```

PVCs and `s3` are no-ops: the repo now matches what runs. The Role change only
affects the next run of the Keycloak bootstrap job.

### A.3 Ingress split

The admission webhook rejects a host and path defined in two Ingresses, so
`wisefood` has to drop /rest and /dc **before** the new Ingresses exist. Run
the two commands back to back. /rest and /dc return 404 for the few seconds
between them.

```sh
tk apply environments/wf-prod -t 'ingress/wisefood$'
tk apply environments/wf-prod -t 'ingress/wisefood-.*' -t ingress/kc-auth
```

`wisefood-internal-only` comes with the second command. After it:
```sh
curl -s -o /dev/null -w '%{http_code}\n' https://demo.wisefood-project.eu/rest/docs                              # 403
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://demo.wisefood-project.eu/dc/api/v1/system/mtm          # 403
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://demo.wisefood-project.eu/rest/api/v1/analytics/internal/events  # 403
```

Checks:
```sh
curl -s -o /dev/null -w '%{http_code}\n' https://demo.wisefood-project.eu/rest/api/v1/system/ping   # 200
curl -s -o /dev/null -w '%{http_code}\n' https://demo.wisefood-project.eu/dc/api/v1/system/ping     # 200
head -c 3000000 /dev/zero | curl -s -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' --data-binary @- https://demo.wisefood-project.eu/rest/api/v1/system/login   # 413
curl -s -o /dev/null -w '%{http_code}\n' https://demo.wisefood-project.eu/app/                       # 200
```
Then sign in through the UI, and as an expert upload a small artifact and an image.

Rollback: `$K delete ingress wisefood-rest wisefood-rest-large wisefood-dc wisefood-dc-upload wisefood-internal-only kc-auth`,
then apply `ingress/wisefood` from `origin/main`.

### A.4 Stateless Deployments (no window needed)

Every Deployment now has a readiness probe, so a new pod that fails to start
never takes traffic and the old pod keeps serving. Apply one at a time and
watch each:

```sh
for d in wisefood-api foodchat recipewrangler foodscholar data-catalog wisefood-ui keycloak; do
  tk apply environments/wf-prod -t deployment/$d && $K rollout status deploy/$d --timeout=15m || break
done
tk apply environments/wf-prod -t cronjob/analytics-retention
```

- **wisefood-api first.** It starts signing FoodChat assertions (the running
  build already does once the Secret exists), stops storing full IPs, and gets
  probes and limits.
- **foodchat.** Check that enforcement is on:
  `$K exec deploy/foodchat -- python -c "import urllib.request;print(urllib.request.urlopen('http://localhost:8000/foodchat/ready').read().decode())"`
  should show `"member_assertions": "enforced"`. Then send one chat turn through
  the UI. A 401 on every FoodChat call means the two sides hold different keys:
  restart wisefood-api.
- **recipewrangler** and **foodscholar.** Their readiness routes (`/ready`,
  `/health/ready`) exist only from RecipeWrangler-Backend#26 and foodscholar#3.
  Apply these Deployments together with those images (bump the image in the
  same change). With an older image the new pod never becomes ready, and the
  rollout stalls on the old pod, harmlessly. RecipeWrangler becomes ready
  only once its warm-ups finish: allow several minutes on a cold db-rw cache.
- **data-catalog** uses `Recreate`: the old pod stops before the new one
  starts, so /dc is down until the new pod is ready (about a minute with
  #2's baked-in model). Do it when no expert is editing.
- **Image previews.** `IMAGE_PREVIEW_ALLOW_ANONYMOUS=true` keeps the deployed
  UI's unsigned recipe-image previews working with the new gateway. Remove it
  once the UI that signs previews is live.
- **keycloak.** The startup probe allows 10 minutes. Two Keycloak pods overlap
  for a moment; sessions survive (they are in the database and the cache).
- **redis** goes last and on its own. Its restart empties the caches and the
  data catalog's embedding queue. First check the queue is empty: in
  `curl -s https://demo.wisefood-project.eu/dc/api/v1/system/health`, look at
  the embedding queue depth. Then:
  `tk apply environments/wf-prod -t deployment/redis && $K rollout status deploy/redis`.

Rollback for any of them: `$K rollout undo deploy/<name>`, then revert the
commit in the repo.

### A.5 StatefulSets (maintenance window, about 30 minutes)

Each apply restarts that store: its pod is deleted, then recreated. While it
restarts, the services using it return errors for one to three minutes. Go
one store at a time, least critical first, and finish each before starting
the next:

```sh
for s in minio elastic neo4j db-rw db; do
  tk apply environments/wf-prod -t statefulset/$s
  $K rollout status sts/$s --timeout=20m || break
  $K get pod $s-0 -o jsonpath='{.status.containerStatuses[0].ready}{"\n"}'
done
```

What to watch:
- **Capabilities.** The stores keep only the capabilities their entrypoints
  need: CHOWN, DAC_OVERRIDE, FOWNER, SETGID and SETUID (plus KILL for neo4j,
  whose tini PID 1 must signal the server). A missing one shows as
  CrashLoopBackOff with "Operation not permitted" in
  `$K logs <pod> --previous`.
- **Readiness and DNS.** db, db-rw and elastic sit behind headless Services,
  which resolve only while the pod is ready. A readiness probe that cannot
  pass makes the store unreachable. Each probe uses the same path the clients
  use (pg_isready over TCP, `/_cluster/health?local=true`), but confirm the pod
  turns `Ready` within a minute.
- **neo4j.** The heap and page cache are now fixed (1-2g heap, 2g cache, 6Gi
  limit). Watch it in Grafana for a day: a `WiseFoodContainerOOMKilled` alert
  means the limit is too low. **Data refreshes:** stopping the Neo4j server
  inside the pod now gets the pod restarted after about 2 minutes (liveness).
  Stop single databases instead (`STOP DATABASE x`), which is how the refresh
  already works.
- **db-rw.** The 4Gi limit also caps the OS cache that keeps
  `release_records()` warm. If RecipeWrangler gets slower afterwards, raise
  the limit; it is not a correctness problem.

Rollback: `$K rollout undo sts/<name>`. If the pod is stuck in
CrashLoopBackOff, the controller does not replace it on its own:
`$K delete pod <name>-0` after the undo.

### A.6 Init Jobs: not applied

The three Jobs ran months ago and are immutable. Their new spec (pinned
digests, no `sysinit` token for es/db-init) takes effect the next time
someone deliberately re-runs one:

```sh
$K delete job auth-init-job && tk apply environments/wf-prod -t job/auth-init-job
```

`ttlSecondsAfterFinished` is deliberately not set: once a TTL deleted a
finished Job, the next `tk apply` would create it again and re-run it, and
auth-init rewrites the Keycloak clients and their Secrets.

### A.7 After applying

```sh
$K get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,RESTARTS:.status.containerStatuses[0].restartCount
$K get events --field-selector reason=Unhealthy --sort-by=.lastTimestamp | tail
```
No pod should be `BestEffort`. A week later, compare each workload's working
set in Grafana with its request and limit, and adjust.

Run the AN-4 truncation (B.11) once wisefood-api runs with
`ANALYTICS_KEEP_FULL_IP=false`.

---

## Part B: plans for the rest

Rough order: B.1 phase 0 and B.2 this week (they remove the two critical
findings' worst cases without a migration), B.6 next (nothing is backed up),
then B.3, B.4, B.1 phase 1, and the rest.

### B.1 IN-1: WiseFood users and services out of Keycloak's `master` realm

**Why.** In `master`, the realm role `admin` is Keycloak's super-administrator
role. The platform uses a realm role called `admin` for its own
administrators, so every platform admin is a Keycloak super-admin. The
wisefood-api service account holds it too (`keycloak-init/run.py`
`enable_service_account(..., "admin")`), and its client secret is mounted in
wisefood-api **and** data-catalog. The public `/dc/api/v1/system/mtm` route
hands that token to anyone holding the foodchat, foodscholar or recipewrangler
client secret. Self-registration and guests live in the same realm.

**Phase 0: no migration, this week.**

1. Close the token handout at the edge: **done in this branch**. The
   `wisefood-internal-only` Ingress refuses `/dc/api/v1/system/mtm` from
   outside; internal callers use `http://data-catalog:8000`. The catalog's
   own fix (wisefood-data-api#2) returns the caller's own token instead.
   `/dc/api/v1/system/login` and the gateway's `/rest/api/v1/system/mtm`
   stay open, because external SDK users call them. Check the controller's
   access log before closing either:
   `kubectl --context k8s-w -n ingress-nginx logs ds/ingress-nginx-controller --since=168h | grep -c '/system/login'`.
2. Take super-admin away from the wisefood-api service account. Give it the
   `master-realm` client roles `manage-users`, `view-users` and `query-users`,
   then remove the realm role `admin`. Run this in a Keycloak admin shell (the
   password is read into the session, never echoed):
   ```sh
   $K exec -it deploy/keycloak -- bash
   read -rs KCPW; /opt/keycloak/bin/kcadm.sh config credentials --server http://localhost:8080 --realm master --user admin --password "$KCPW"
   SA=$(/opt/keycloak/bin/kcadm.sh get clients -r master -q clientId=wisefood-api --fields id --format csv --noquotes)
   SAU=$(/opt/keycloak/bin/kcadm.sh get clients/$SA/service-account-user -r master --fields id --format csv --noquotes)
   /opt/keycloak/bin/kcadm.sh add-roles -r master --uid $SAU --cclientid master-realm --rolename manage-users --rolename view-users --rolename query-users
   /opt/keycloak/bin/kcadm.sh remove-roles -r master --uid $SAU --rolename admin
   ```
   Test right after: guest creation (`POST /rest/api/v1/system/guest`), the
   guest reaper, the claim flow, the console's user list and role changes.
   Keycloak should refuse to let a `manage-users` holder grant an admin role
   it does not hold itself; confirm this on the scratch copy. If so, the
   console can no longer make someone a platform admin. While the platform
   role is still `master`'s super-admin role, that is the intended effect:
   platform admins are then made by hand by an operator.
   Rollback: add the `admin` role back.
3. List who holds `admin` in `master` and keep it to the operators:
   `kcadm.sh get roles/admin/users -r master --fields username`.

**Phase 1: a `wisefood` realm (maintenance window of about 2 hours, every user signs in again).**

User IDs must survive the move. They are the `sub` every service stores
(households, members, chats, analytics), and `wisefood.household.owner_id`
has a foreign key to `keycloak.user_entity(id)` that is `NOT NULL` with
`ON DELETE SET NULL`: deleting a household owner from `master` fails until
that key is dropped.

1. Rehearse everything below on a copy first. Restore a `pg_dumpall` of `db`
   into a scratch namespace and run a scratch Keycloak on it.
2. Announce the window. Turn on maintenance mode from the console's Platform
   Operations page.
3. Back up: `$K exec db-0 -- pg_dumpall -U postgres | gzip > pre-realm-$(date +%F).sql.gz`.
4. Stop Keycloak: `$K scale deploy/keycloak --replicas=0`.
5. Export `master` with its users, from a one-off pod on the Keycloak image
   with the same database settings as the Deployment:
   `kc.sh export --realm master --users same_file --file /tmp/master.json`.
   Copy the file out with `kubectl cp`. It holds password hashes, so keep it
   on an encrypted disk and delete it after the window.
6. Transform the export into `wisefood-realm.json` (a reviewed script, not by
   hand):
   - `realm: "wisefood"`; drop the `master`-only clients (`master-realm`,
     `security-admin-console`, `admin-cli`, `broker`, the `*-realm` clients);
   - keep every user except `admin` and the `service-account-*` users,
     **with `id`, credentials, federated identities (Google) and required
     actions**;
   - keep the realm roles `admin`, `expert`, `agent` and `guest`. In
     `wisefood`, `admin` is an ordinary role, so platform admins stop being
     Keycloak admins;
   - keep the clients wisefood-ui, wisefood-api, foodscholar, recipewrangler,
     foodchat and minio, the client scope `wisefood-api-scope`, the Google
     identity provider, SMTP, the themes and the events settings;
   - set the token lifetimes from B.8 here.
7. Drop the foreign key and move the users:
   ```sql
   -- on db, database wisefood, as postgres
   ALTER TABLE wisefood.household DROP CONSTRAINT household_owner_id_fkey;  -- check the name with \d wisefood.household
   ```
   Delete the moved users from `master` (kcadm, scripted from the export's
   IDs). Then import, from the one-off pod:
   `kc.sh import --file /tmp/wisefood-realm.json --override false`.
   ```sql
   ALTER TABLE wisefood.household ADD CONSTRAINT household_owner_id_fkey
     FOREIGN KEY (owner_id) REFERENCES keycloak.user_entity(id) NOT VALID;
   ALTER TABLE wisefood.household VALIDATE CONSTRAINT household_owner_id_fkey;
   ```
8. Least privilege in `wisefood`:
   - the wisefood-api service account gets only `realm-management` →
     `manage-users`, `view-users` and `query-users`;
   - foodscholar, recipewrangler and foodchat get only `agent`;
   - the data catalog gets its own client (`data-catalog`) and stops mounting
     `kc-wisefood-api-secret`.
9. Configuration:
   - `lib/pim.libsonnet` `keycloak.REALM: 'wisefood'`. This moves
     `KEYCLOAK_REALM`, the issuer URL, the UI's `VITE_KEYCLOAK_REALM` and the
     `kc-auth` rate-limited paths;
   - `core-components/keycloak-init/run.py`: target realm `wisefood`, and stop
     `enable_service_account(..., "admin")`.

   Then start Keycloak, re-run auth-init (A.6, which regenerates and writes
   the `kc-*-secret` Secrets: this is the rotation of IN-1 step 5), and restart
   every service. MinIO's OIDC configuration (config URL, claim) points at the
   new realm through the same job.
10. In `master`: registration off, the Google identity provider removed, only
    operator accounts left.
11. Checks: sign-up, Google login, guest, household access for an existing
    user, an expert route, FoodChat. Then turn maintenance mode off.

Rollback: before step 7, scale Keycloak back up and abort. After step 7,
restore the `keycloak` schema from the step 3 dump
(`pg_restore`/`psql` of that schema), re-add the foreign key, and revert the
realm config. Risk: users with sessions lose them (planned); any service
missed in step 9 rejects tokens (it would show at once in step 11).

### B.2 IN-2: separate admin passwords; admin consoles off the Internet

1. Two new Secrets, generated in place:
   ```sh
   $K create secret generic keycloak-admin-pass --from-literal=password="$(openssl rand -base64 30)"
   $K create secret generic minio-root-pass     --from-literal=password="$(openssl rand -base64 30)"
   ```
2. Keycloak: `KEYCLOAK_ADMIN_PASSWORD` is only read when the admin user is
   first created, so rotate the live password with kcadm. In the admin shell
   of B.1 phase 0, run `kcadm.sh set-password -r master --username admin`
   without `--new-password`, so it prompts for the value instead of taking it
   on the command line. Paste the value stored in `keycloak-admin-pass`.
   Then point the config at the new Secret:
   `environments/wf-prod/main.jsonnet` `keycloak.sysadmin_pass: "keycloak-admin-pass"`.
3. MinIO: give the apps their own users first, then change root.
   ```sh
   kubectl --context k8s-w -n wf-prod port-forward svc/minio 19000:9000 &   # stop it afterwards
   mc alias set wfroot http://127.0.0.1:19000 root   # mc prompts for the secret key
   mc admin user add wfroot svc-catalog   # prompts; store the same value in Secret minio-catalog-creds
   mc admin user add wfroot svc-api       # likewise, minio-api-creds
   cat > catalog-rw.json <<'EOF'
   {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::catalog","arn:aws:s3:::catalog/*"]}]}
   EOF
   mc admin policy create wfroot catalog-rw catalog-rw.json && mc admin policy attach wfroot catalog-rw --user svc-catalog
   # svc-api: the same for the buckets system and images
   ```
   Then in `lib/catalog.libsonnet` and `lib/api.libsonnet`, `MINIO_ROOT` and
   `MINIO_ROOT_PASSWORD` come from those Secrets (the variable names stay: the
   code uses them as access and secret key). Roll both. Finally set
   `minio.minio_root: "minio-root-pass"` and roll MinIO, which reads root from
   its env at every start. The Keycloak bootstrap job keeps root, for MinIO's
   OIDC setup.
4. Consoles. **Decision needed: the allowlist** (office addresses and/or a VPN
   range). Confirm first that the controller sees real client addresses: in
   the controller's access log, a request you make from outside should show
   your public IP. Then:
   ```jsonnet
   // lib/ingress.libsonnet: Keycloak's admin console and admin REST API, allowlisted
   ingress_kc_admin: ingress(pim, config, "kc-admin",
       annotations = { "nginx.ingress.kubernetes.io/whitelist-source-range": "<CIDR>,<CIDR>" },
       host = dns.kc_domain(config),
       paths = [["/admin", "Prefix", "keycloak", "keycloak-kc"]],
       tls_name = tls_secret_name(pim, "kc"), issue_cert = false),
   ```
   Add the same annotation to `ingress_s3_console`, or delete that Ingress and
   reach the console with `kubectl port-forward svc/minio 9001:9001`. The
   services call Keycloak's admin API at `http://keycloak:8080` inside the
   cluster, so they are unaffected.

Rollback: point the config back at `sysadmin-pass`. Keep the old Secret until
everything has run on the new ones for a week.

### B.3 IN-3: one database role per service; Keycloak isolated

1. **The platform role stops reading Keycloak's tables.** Today it can read
   client secrets and realm signing keys. Platform code only needs the foreign
   key (B.1); keep login events readable for reports. On `db` (database
   `wisefood`, as postgres):
   ```sql
   REVOKE SELECT, REFERENCES ON ALL TABLES IN SCHEMA keycloak FROM wisefood;
   ALTER DEFAULT PRIVILEGES IN SCHEMA keycloak REVOKE SELECT ON TABLES FROM wisefood;
   GRANT REFERENCES (id) ON keycloak.user_entity TO wisefood;
   GRANT SELECT ON keycloak.event_entity, keycloak.admin_event_entity TO wisefood;
   ALTER ROLE wisefood NOCREATEROLE;
   ```
   Change `core-components/postgres/.../10_init_db.sh` and wisefood-api's
   `init-db` (`GRANT SELECT, REFERENCES ON ALL TABLES IN SCHEMA keycloak`) the
   same way, or a re-run brings the grants back. Test: the console's analytics
   and user pages, guest creation and deletion.
2. **RecipeWrangler off the superuser.** On `db-rw`, per dated database (and
   again in every data-refresh runbook):
   ```sql
   CREATE ROLE recipewrangler LOGIN PASSWORD '<from Secret recipewrangler-db-pass>';   -- run via psql -v, not typed
   GRANT CONNECT ON DATABASE nutrients_20261211 TO recipewrangler;
   \c nutrients_20261211
   GRANT USAGE ON SCHEMA public TO recipewrangler;
   GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO recipewrangler;
   GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO recipewrangler;
   ```
   Schema migrations (alembic) keep running as postgres, by the operator.
   Config: `NUTRITION_USER: "recipewrangler"`, `NUTRITION_PASSWORD` from
   `recipewrangler-db-pass`.
3. **db-rw gets its own superuser password:** `ALTER ROLE postgres PASSWORD ...`
   on db-rw, a new Secret `postgres-rw-db-pass`, and db-rw's env reads it.
   `POSTGRES_PASSWORD` only matters at initdb, so the restart is harmless.
4. **Split `wisefood-db-pass`.**
   - FoodChat gets a `foodchat` role owning the `foodchat` database. Do not use
     `REASSIGN OWNED BY wisefood`: it would also hand over the `wisefood`
     database itself. Generate per-object statements instead:
     ```sql
     CREATE ROLE foodchat LOGIN PASSWORD '...';
     ALTER DATABASE foodchat OWNER TO foodchat;
     \c foodchat
     SELECT format('ALTER %s %I.%I OWNER TO foodchat;', CASE c.relkind WHEN 'S' THEN 'SEQUENCE' WHEN 'v' THEN 'VIEW' ELSE 'TABLE' END, n.nspname, c.relname)
       FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND c.relkind IN ('r','S','v') \gexec
     ```
   - FoodScholar: list the tables it creates or reads in `wisefood` (its
     `init_db()`), then a `foodscholar` role with exactly those.
   - The retention CronJob: a role with `DELETE` on the analytics schema.
5. **Keycloak in its own database** (after B.1, which already drops and
   re-adds the cross-schema foreign key): `pg_dump -n keycloak` → a new
   database `keycloak` owned by `keycloak`, and `KC_DB_URL` points at it. A
   foreign key cannot cross databases, so the platform keeps `owner_id`
   without one, and the gateway's user deletion handles the households (it
   already deletes guests' households).

Rollback: every step is a grant, a role or a Secret reference; restore the
previous grant or reference. Rehearse 1 and 2 on a scratch copy.

### B.4 IN-4: a network where anything can reach anything

flannel does not enforce NetworkPolicies, so no policy in this cluster
(including those in `clue`, `kube-radar` and `lawtrack`) has any effect.
**Decision for the `server` project**, because it changes the cluster for all
tenants and the CI runners.

Options:
- **A. kube-router as policy controller only** (`--run-router=false
  --run-service-proxy=false --run-firewall=true`), next to flannel. It does
  not touch pod networking; the policies are iptables and ipsets. Smallest
  change, and it can be removed again. **Recommended.**
- **B. Canal** (Calico policy on flannel networking): a mature policy engine.
  It replaces the flannel DaemonSet, and nodes lose pod networking briefly
  while it rolls.
- **C. Cilium**: the most capable, but a CNI migration. Not worth it for this
  cluster.

Steps for A:
1. Read the three existing tenant policies with their owners first: they
   start being enforced on day one.
2. Install the DaemonSet in a window and test from a throw-away pod that the
   existing policies behave as their owners expect.
3. Then wf-prod policies, written now but applied only after the controller
   runs (with no controller they would do nothing, and they should not become
   enforced by surprise on the day it is installed). Start with default-deny
   ingress plus:

   | to | allow from |
   |---|---|
   | db:5432 | wisefood-api, foodchat, foodscholar, keycloak, analytics-retention, the init jobs |
   | db-rw:5432 | recipewrangler |
   | elastic:9200 | data-catalog, foodscholar, recipewrangler, wisefood-api, es-init |
   | redis:6379 | data-catalog, foodscholar, recipewrangler, wisefood-api |
   | neo4j:7687/7474 | foodscholar, recipewrangler |
   | minio:9000/9001 | ingress, data-catalog, wisefood-api, auth-init |
   | foodchat:8000, recipewrangler:8001, foodscholar:8001 | wisefood-api (and foodchat → recipewrangler, foodscholar) |
   | data-catalog:8000 | ingress, wisefood-api, foodchat, foodscholar |
   | wisefood-api:8000 | ingress, foodchat, foodscholar, data-catalog, recipewrangler (analytics ingest) |
   | wisefood-ui:80, keycloak:8080 | ingress; keycloak also from every app (token and admin calls) |

   "ingress" means two sources. The controller DaemonSet is hostNetwork on
   wnode07, so its traffic arrives from the node (`192.168.0.4/32` and its
   flannel address in `10.244.5.0/24`). There is also a controller Deployment
   pod in namespace `ingress-nginx`. Check that kubelet probes still pass:
   kube-router allows traffic from the local node, but verify it.
   Once the policies are on, narrow the gateway's `TRUSTED_PROXY_CIDRS` to the
   ingress addresses (see the comment in `lib/api.libsonnet`).

Meanwhile, authentication on every store, which needs no CNI change:
- **Redis:** a password. Clients first: RecipeWrangler takes
  `REDIS_URL=redis://:$(REDIS_PASSWORD)@redis:6379`; wisefood-api, the data
  catalog and FoodScholar need a `REDIS_PASSWORD` setting in code (check
  each). Then the server: `redis-server --requirepass $(REDIS_PASSWORD)` from
  Secret `redis-pass`. Redis 7 errors on `AUTH` when no password is set, so do
  it in one window, or with an ACL user added first and `default` disabled
  last.
- **Elasticsearch:** `xpack.security.enabled=true` (no transport TLS needed
  with `discovery.type=single-node`), `ELASTIC_PASSWORD` from a Secret, and
  one user or API key per service with index-scoped roles. Every client has
  to send credentials (`http://user:pw@elastic:9200` works for the Python
  clients). One window, after a snapshot (B.6).
- **Neo4j:** authentication is already on. Enterprise RBAC can give
  RecipeWrangler read access to its own database only, and FoodScholar to
  `neo4j` only.
- **MinIO:** per-app users (B.2).
- **Internal APIs:** the signed member assertions (FoodChat now;
  RecipeWrangler and FoodScholar as their builds ship).

### B.5 IN-5 / FC-1: done in config

The reference is required and the Secret is created in A.1. Remaining: check
`analytics-ingest-secret` (it exists) and `maxmind-license-key` (optional by
design). FoodChat's own change makes it refuse member requests when the key
is missing, as a second layer.

### B.6 IN-6: backups that leave the cluster

**Decision needed: an off-cluster S3 target** (provider, bucket, credentials,
retention). The Longhorn backup target is cluster-wide, so agree it in the
`server` project. Until then, the A.2 dump at least gets `db` off the cluster.

1. **Longhorn volume backups** (crash-consistent; Postgres, Neo4j and ES
   recover from these as from a power cut):
   ```sh
   kubectl --context k8s-w -n longhorn-system create secret generic longhorn-backup-s3 \
     --from-literal=AWS_ACCESS_KEY_ID=<id> --from-file=AWS_SECRET_ACCESS_KEY=<file> --from-literal=AWS_ENDPOINTS=<https://endpoint>
   kubectl --context k8s-w -n longhorn-system patch backuptarget default --type merge \
     -p '{"spec":{"backupTargetURL":"s3://<bucket>@<region>/longhorn","credentialSecret":"longhorn-backup-s3","pollInterval":"5m0s"}}'
   ```
   ```yaml
   apiVersion: longhorn.io/v1beta2
   kind: RecurringJob
   metadata: {name: wf-prod-daily, namespace: longhorn-system}
   spec: {task: backup, cron: "30 2 * * *", retain: 7, concurrency: 1, groups: [], labels: {}}
   ---
   apiVersion: longhorn.io/v1beta2
   kind: RecurringJob
   metadata: {name: wf-prod-db-hourly, namespace: longhorn-system}
   spec: {task: snapshot, cron: "15 * * * *", retain: 24, concurrency: 1, groups: [], labels: {}}
   ```
   Label the volumes (names from `$K get pvc`):
   `kubectl --context k8s-w -n longhorn-system label volume <pvc-...> recurring-job.longhorn.io/wf-prod-daily=enabled`
   for postgres-storage, postgres-rw-storage, neo4j-storage, minio-storage
   and elastic-storage; `wf-prod-db-hourly` on postgres-storage.
2. **Logical dumps** (the restore you can read). Add a CronJob to this repo:
   nightly `pg_dumpall` of `db` piped to the off-site bucket
   (`pg_dumpall -h db -U postgres | gzip | mc pipe offsite/<bucket>/db/$(date +%F).sql.gz`),
   on `postgres:17.6-alpine` plus `mc`, with credentials from a Secret
   `backup-s3`, no service-account token, and its own resources. Expire
   objects after 30 days with a bucket lifecycle rule. db-rw is rebuilt from
   the refresh bundles, so it needs a weekly dump at most.
3. **Neo4j** (Enterprise supports online backup): set
   `NEO4J_server_backup_listen__address=0.0.0.0:6362` and run a nightly
   CronJob on the Neo4j image:
   `neo4j-admin database backup --from=neo4j:6362 --to-path=/backup '*'`,
   then copy to S3. With B.4 in place, allow 6362 only from that job.
4. **Elasticsearch** holds primary data: catalog entities and course-type
   annotations that exist nowhere else. Register an S3 snapshot repository
   (credentials through `elasticsearch-keystore`, added by an init
   container) and a daily SLM policy:
   ```json
   PUT _slm/policy/nightly {"schedule":"0 30 1 * * ?","name":"<nightly-{now/d}>","repository":"offsite","config":{"indices":["*"]},"retention":{"expire_after":"30d","min_count":5}}
   ```
5. **MinIO:** nightly `mc mirror --overwrite wf/ offsite/<bucket>/minio/`.
   Move the `dumps` bucket's contents off the 15 GB volume (this also frees
   it, IN-18).
6. **Restore drill, every quarter.** Restore last night's Longhorn backup of
   postgres-storage into a new volume in a scratch namespace, start Postgres
   on it, and compare row counts with production. Restore the `pg_dumpall`
   into another scratch Postgres. Time both. Record RPO, RTO and the date in
   the deployment notes.

### B.7 IN-9: single points of failure

Single replicas are acceptable for a pilot. Record that decision, and take
the cheap wins:
- **Spread the stores.** db, db-rw, neo4j and minio all run on wnode04. Add
  `podAntiAffinity` (preferred) between them. Each one moves on its next
  restart; Longhorn reattaches its volume on the new node.
- **ES health.** Set `number_of_replicas` to 0, so a single node reports
  green and its health alerts mean something:
  `PUT _all/_settings {"index":{"number_of_replicas":0}}`, plus an index
  template defaulting to 0.
- **Ingress.** Label a second node `ingress=true` (the DaemonSet follows). Use
  MetalLB, which is already installed (`metallb-system`), for a floating
  address the router forwards to, so losing wnode07 no longer takes all four
  hosts offline. Needs a router change.
- **Two replicas** for wisefood-ui (stateless) at once. Do the same for
  wisefood-api and data-catalog after checking for in-process state: the
  catalog's embedding worker thread, the API's schedulers.

### B.8 IN-13: Keycloak hardening and upgrade

1. **Token lifetimes:** access tokens 15 minutes instead of 3 hours (the UI
   refreshes on its own). Session idle and max as now.
   `kcadm.sh update realms/<realm> -s accessTokenLifespan=900`. Also change
   `run.py` (`accessTokenLifespan = 10800`), or the next bootstrap run puts it
   back.
2. **Preview features:** drop `--features=token-exchange,admin-fine-grained-authz`
   (`lib/keycloak.libsonnet` command, and the image's ENTRYPOINT). Nothing in
   the services' sources uses them; check on a scratch copy that the console's
   user management still works.
3. **Redirect URIs:** `wisefood-ui` from `https://demo.wisefood-project.eu/*`
   to `https://demo.wisefood-project.eu/app/*`, in `run.py` and live with
   kcadm. Check the UI's login callback and silent-SSO page are under `/app/`
   first.
4. **Upgrade to Keycloak 26.x** (25 is out of support). Steps:
   - `core-components/keycloak/Dockerfile` `FROM quay.io/keycloak/keycloak:26.<x>`;
   - in `lib/keycloak.libsonnet`, `KC_PROXY: edge` becomes
     `KC_PROXY_HEADERS: xforwarded` (removed in 26); hostname v2 takes the
     full-URL `KC_HOSTNAME` as now, and `KC_HOSTNAME_ADMIN` can then become
     the internal URL;
   - Liquibase migrates the schema on first start, so back up first (B.6);
   - rehearse on a scratch copy of `db`.

   Rollback: the database cannot go back after the migration, so the
   rollback is restoring the dump with the old image.

### B.9 IN-10: images that carry data

All 13 `wisefood/*` Docker Hub repositories are public.
- **Data inside images.** `wisefood/neo4j` holds a 0.74 GB graph dump and
  `wisefood/postgres-rw` the nutrient dump.
  - **Decision:** make those two private. Pods pull with `wisefood-regcred`
    on the default service account; check first that its account can read
    private repositories in the org.
  - Better: stop baking dumps into images. The neo4j-import init container
    and the db-rw init script can fetch them from MinIO instead.
- **Neo4j Enterprise.** `wisefood/neo4j` redistributes Neo4j Enterprise
  5.24.2 publicly and runs it with `NEO4J_ACCEPT_LICENSE_AGREEMENT=yes`.
  **Decision:** get a licence (Neo4j has startup and academic programmes),
  or move to Community. Community allows a single user database, while
  FoodScholar uses `neo4j` and RecipeWrangler uses its dated database, so
  that means two instances (or one graph with namespaced labels).
- **Source repositories.** platform-deployment and core-components are
  public, so the realm design is readable. Less urgent once B.1 is done.

### B.10 IN-12 (rest), IN-11 (rest), IN-19 (rest)

- **Pod Security Admission.** The namespace is not managed by this repo.
  After Part A, every pod meets `baseline` (the added capabilities are all in
  baseline's allowed set), so:
  `kubectl --context k8s-w label ns wf-prod pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/audit=restricted`.
- **runAsNonRoot for the root images:** wisefood-api, data-catalog,
  foodscholar, recipe-wrangler and the UI (`nginxinc/nginx-unprivileged`, port
  8080). Add a numeric `USER` in each Dockerfile, with writable directories
  owned by it (model caches, `/mnt/tmp`, the html directory), then
  `runAsNonRoot: true` here. FoodChat: give its user a fixed uid
  (`useradd -u 10001`), and it can have `runAsNonRoot` too.
  `readOnlyRootFilesystem` after that, with emptyDirs for the write paths.
- **Mirror the third-party images** into the `wisefood` org: `stelareu/minio`
  (MinIO no longer publishes images, so there is no official drop-in) and
  `petroud/stelar-tuc:podinit`. Do it with `crane copy` / `skopeo copy` from
  a machine with disk to spare (not this server), then update the digests
  here. Also update `wisefoodctl.py`'s template, which still writes
  `stelareu/minio:latest`.
- **The application images** stay with PR #3 and their own release process.
  The analytics CronJob and the geoip init container use the API image, so
  they follow its pin automatically.

### B.11 AN-4: addresses already stored

After A.4 (`ANALYTICS_KEEP_FULL_IP=false` live), truncate what was stored
before. Coordinate with the analytics change: it may ship this as a migration
instead. On `db`, database `wisefood`:
```sql
SELECT count(*) FROM analytics.client_session
 WHERE ip_prefix IS NOT NULL AND ip_prefix NOT LIKE '%/%';
BEGIN;
UPDATE analytics.client_session
   SET ip_prefix = CASE WHEN family(ip_prefix::inet) = 4
                        THEN network(set_masklen(ip_prefix::inet, 24))::text
                        ELSE network(set_masklen(ip_prefix::inet, 48))::text END
 WHERE ip_prefix IS NOT NULL AND ip_prefix NOT LIKE '%/%' AND ip_prefix ~ '^[0-9A-Fa-f:.]+$';
COMMIT;
```
The consent ledger also stores a full IP (gateway GW-16); that is the
gateway's change.

### B.12 IN-14: credentials on the shared server

`wf-prod.yaml`, `RecipeWrangler-Backend/.env` and `wisefood-ui/.env` are
mode 664 in directories every local account can traverse (liza, ubuntu and
linuxbrew included). nbakats and dpetrou share the group `devs`, so restrict
the files to that group rather than to one person:
```sh
chgrp devs /mnt/workspaces/wisefood/platform-deployment/wf-prod.yaml \
           /mnt/workspaces/wisefood/RecipeWrangler-Backend/.env /mnt/workspaces/wisefood/wisefood-ui/.env
chmod 640  /mnt/workspaces/wisefood/platform-deployment/wf-prod.yaml \
           /mnt/workspaces/wisefood/RecipeWrangler-Backend/.env /mnt/workspaces/wisefood/wisefood-ui/.env
```
**Coordinate with nbakats before changing them** (through the board): their
sessions may read these files. Then:
- Move the values into sops+age (both people's keys) or `pass`. The
  platform's internal keys no longer need to be in `wf-prod.yaml` at all:
  `@@GENERATE@@` creates them in the cluster.
- Find out whether the registry credential in `wf-prod.yaml` /
  `wisefood-regcred` can push. If so, replace it with a read-only Docker Hub
  token: a push token on a shared disk is a way into every pod's image.
- Port-forwards to production end with the task that opened them. None were
  running on 24 Dec at the time of writing.

### B.13 IN-15: `help-media` lists its contents to anyone

The bucket policy lives in MinIO, not in this repo. `mc anonymous set download`
(MinIO's canned read-only policy) also grants `s3:ListBucket`. Replace it
with read-only access to objects:
```sh
cat > help-media-read.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":["*"]},"Action":["s3:GetObject"],"Resource":["arn:aws:s3:::help-media/*"]}]}
EOF
mc anonymous get-json wfroot/help-media      # keep a copy of the current policy
mc anonymous set-json help-media-read.json wfroot/help-media
curl -s -o /dev/null -w '%{http_code}\n' 'https://s3.wisefood-project.eu/help-media/?list-type=2'   # 403
```
The help panel fetches named files (its manifest, the clips), so it keeps
working: open it in the UI to check. Move `help-media/backup/` and
`help-media/recipewrangler/` to a private bucket.

### B.14 IN-16 (rest): security headers for the app

`https://demo.wisefood-project.eu/app/` sends no `X-Content-Type-Options`,
`X-Frame-Options` or `Referrer-Policy`, although the UI image's
`nginx.conf.template` declares them. nginx drops a `server`-level
`add_header` in any `location` that has an `add_header` of its own, and
`location /app/` and `location /` both set `Cache-Control`. Fix it in the UI
repository: repeat the headers in those locations (an `include` file keeps
it to one line each).

**CSP:** first ship it as `Content-Security-Policy-Report-Only` and collect
violations. The app talks to Sentry, Flows, the Keycloak host and the S3
host. Enforce it once the reports are clean.

Not at the ingress: per-Ingress response headers need the controller-wide
`global-allowed-response-headers`, and snippet annotations are disabled on
this controller. That would be a `server` decision for a single tenant's
benefit.

### B.15 IN-17: Redis and Elasticsearch

- **Redis.** Restarting it drops the catalog's embedding queue and the job
  IDs already handed out. Either make it a StatefulSet with a 1Gi PVC and
  `--appendonly yes`, or move the queue to Postgres (catalog change). The
  image is now pinned (A).
- **Elasticsearch.** Upgrade within 8.x (8.14.3 is from mid-2024): snapshot
  (B.6), change the image here, roll. Replicas to 0 (B.7).

### B.16 IN-18: storage

The alerts are in this branch (`wisefood-alerts`). Where they go depends on
Alertmanager's receivers in the `monitoring` namespace: check that a
`WiseFoodVolumeFilling` alert actually reaches someone. Free MinIO by moving
the dumps off it (B.6).

### B.17 GW-14 and GW-9: gateway settings

- **GW-14.** Done in this branch: `API_DOCS_ENABLED=false` and
  `CORS_ORIGINS` set to the app's own origin (wisefood-api#4), and the ingress
  refuses /rest and /dc docs for the builds that still serve them. The data
  catalog's #2 turns its docs off itself and narrows CORS by default.
- **Langfuse.** The gateway and FoodScholar still carry the dead Langfuse
  address and the keys. They have the same problem as FoodChat: every call
  waits on an address that does not answer, and the SDK defaults to Langfuse
  Cloud if only the address is removed. Either restore a reachable Langfuse,
  or remove all three settings there too, as was done for FoodChat.
- **GW-9.** The ingress side is recorded in `lib/ingress.libsonnet`: with the
  controller defaults, `X-Forwarded-For` holds exactly the peer address. Keep
  `use-forwarded-headers` off in the controller ConfigMap
  (`ingress-nginx/ingress-nginx-controller`). Note that the cluster runs two
  ingress-nginx controllers with the same class: the hostNetwork DaemonSet on
  wnode07, and a Deployment on wnode05 reachable only inside the cluster.

### Other things noticed

- A Service `chromadb` exists in wf-prod with no workload behind it (the
  repo has `lib/chromadb.libsonnet`, not deployed). Remove it, or deploy the
  component if RecipeWrangler's `CHROMA_HOST` is meant to work.
- The `s3` Ingress carries `proxy-set-header` / `proxy-set-headers`
  annotations that ingress-nginx does not read. They are harmless and
  misleading: drop them in a later cleanup.
- `environments/minikube.dev` does not evaluate (before this branch too):
  its image list and secrets block lack keys the libraries use (`API`,
  `foodchat_assertion`, ...).
