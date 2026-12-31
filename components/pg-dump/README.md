# pg-dump

Kustomize Component: logical backups of a CNPG database that only leave the
cluster encrypted. For the Cluster in the consuming app it creates:

- `CronJob/<cluster>-dump`: `pg_dump -Fc` every 6 hours onto
  `PVC/<cluster>-dump`, keeping the newest 3 files. The image is copied from the
  Cluster's `imageName`, so `pg_dump` always has the server's major version.
- `ReplicationSource/<cluster>-dump`: VolSync restic upload of that volume,
  18 minutes after each dump, to repository `pg-dump/<cluster>`. Keeps the 8
  newest snapshots and 30 dailies.

One database (`app`) per cluster is dumped. Roles are not: CNPG creates `app`
and `postgres` itself. Anything written after the last dump is lost in a restore
(up to 6 hours, plus the upload delay if the dump volume is gone too).

## Usage

```yaml
components:
  - ../../components/pg-dump
configMapGenerator:
  - name: pg-dump-params
    options:
      disableNameSuffixHash: true
      annotations:
        config.kubernetes.io/local-config: "true"
    literals:
      - dumpSchedule=0 */6 * * *
      - uploadSchedule=18 */6 * * *
      - size=5Gi # room for 4 dumps: 3 kept plus the one being written
```

The app's Flux Kustomization needs `external-secrets` and `volsync` in
`dependsOn`. Stagger the minutes across apps.

## Merge order (moving off Barman)

1. Merge the branch that adds this component. Check that dumps and uploads succeed.
2. Do the restore test below (steps 1 to 5) for the databases.
3. Merge the removal of `spec.backup` and the ScheduledBackups.
4. Wait until no Cluster prints a Barman store, then merge the removal of
   `infra/backup` (the S3 Secrets). `spec.backup.target` may remain; the API
   server adds it by default.

   ```sh
   kubectl -n default get clusters.postgresql.cnpg.io \
     -o custom-columns=NAME:.metadata.name,STORE:.spec.backup.barmanObjectStore
   ```

5. By hand, purge the old Barman objects under `<cluster>/` in the bucket,
   including old object versions and delete markers.

## Restore

Do steps 1 to 4 as a test before relying on these backups. Set these first:

```sh
DB=vaultwarden-database   # the Cluster name
SIZE=2Gi                  # size of PVC/$DB-dump
IMAGE=$(kubectl -n default get cluster $DB -o jsonpath='{.spec.imageName}')
```

The blocks below create scratch objects by hand. Flux does not manage or prune
them, so delete them afterwards (step 5).

### 1. Restore the dump volume from restic

```sh
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pg-restore
  namespace: default
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: org.democratic-csi.nvmeof
  resources:
    requests:
      storage: $SIZE
---
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata:
  name: pg-restore
  namespace: default
spec:
  trigger:
    manual: once
  restic:
    repository: $DB-dump-restic
    destinationPVC: pg-restore
    copyMethod: Direct
    cacheCapacity: 1Gi
    cacheStorageClassName: org.democratic-csi.nvmeof
    moverSecurityContext:
      runAsUser: 26
      runAsGroup: 26
      fsGroup: 26
EOF
kubectl -n default wait replicationdestination/pg-restore \
  --for=jsonpath='{.status.lastManualSync}'=once --timeout=15m
kubectl -n default get replicationdestination pg-restore -o jsonpath='{.status.latestMoverStatus}'
```

The result must be `Successful`. For an older snapshot, set
`spec.restic.restoreAsOf` (RFC 3339 time).

### 2. Mount it, and start a scratch database

For immich, also copy the whole `spec.postgresql` block from
`apps/immich/cnpg-cluster.yaml` into the Cluster below.

```sh
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pg-restore
  namespace: default
spec:
  securityContext:
    runAsUser: 26
    runAsGroup: 26
    fsGroup: 26
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: shell
      image: $IMAGE
      command: [sleep, "86400"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
      volumeMounts:
        - name: dump
          mountPath: /restore
  volumes:
    - name: dump
      persistentVolumeClaim:
        claimName: pg-restore
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: restore-test
  namespace: default
spec:
  instances: 1
  enablePDB: false
  imageName: $IMAGE
  storage:
    size: 15Gi
    storageClass: org.democratic-csi.nvmeof
EOF
kubectl -n default wait pod/pg-restore cluster/restore-test --for=condition=Ready --timeout=10m
kubectl -n default exec pg-restore -- ls -l /restore
```

### 3. Restore into the scratch database

```sh
FILE=app-YYYYMMDDTHHMMSSZ.dump   # from the listing above
kubectl -n default exec pg-restore -- cat /restore/$FILE \
  | kubectl -n default exec -i restore-test-1 -c postgres -- pg_restore -d app --exit-on-error
```

`pg_restore` runs as the superuser, so it can create the extensions. If it fails
while building an index or constraint with "function ... does not exist" (Immich
documents this for its own restores), recreate the database and restore with the
search path rewritten:

```sh
kubectl -n default exec restore-test-1 -c postgres -- sh -c 'dropdb --force app && createdb -O app app'
kubectl -n default exec pg-restore -- pg_restore -f - /restore/$FILE \
  | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
  | kubectl -n default exec -i restore-test-1 -c postgres -- psql -d app -v ON_ERROR_STOP=1 --single-transaction
```

### 4. Compare row counts

```sh
COUNTS="select table_schema, table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1] as rows from information_schema.tables where table_type = 'BASE TABLE' and table_schema not in ('pg_catalog', 'information_schema') order by 1, 2"
for pod in $DB-1 restore-test-1; do
  echo "== $pod"
  kubectl -n default exec $pod -c postgres -- psql -d app -At -c "$COUNTS"
done
```

The live database has moved on since the dump, so busy tables will differ a
little. Missing tables or large gaps are a failure.

### 4b. Compare per-database settings

`ALTER DATABASE ... SET` is not part of a plain restore. Immich sets
`vchordrq.probes` this way when it creates VectorChord, and one of its
migrations sets `search_path`.

```sh
SETTINGS="select coalesce(r.rolname, '(all roles)'), c from pg_db_role_setting s join pg_database d on d.oid = s.setdatabase left join pg_roles r on r.oid = s.setrole, unnest(s.setconfig) c where d.datname = 'app' order by 1, 2"
for pod in $DB-1 restore-test-1; do
  echo "== $pod"
  kubectl -n default exec $pod -c postgres -- psql -d postgres -At -c "$SETTINGS"
done
```

The dump does carry the settings. To apply them to the scratch database, then
run the comparison again:

```sh
kubectl -n default exec pg-restore -- pg_restore --create --schema-only -f - /restore/$FILE \
  | grep -E '^ALTER (DATABASE app|ROLE [^ ]+ IN DATABASE app) SET ' \
  | kubectl -n default exec -i restore-test-1 -c postgres -- psql -d postgres -v ON_ERROR_STOP=1
```

No output from that command means the dump holds no settings. A setting that is
on the live database but not in the dump was made after the dump.

### 5. Clean up

```sh
kubectl -n default delete cluster/restore-test pod/pg-restore replicationdestination/pg-restore
kubectl -n default delete pvc/pg-restore
```

### Restoring the real database

Do this only after steps 1 to 4b worked with the same file, and keep the
`pg-restore` pod. Run it in bash or zsh. `<app>` is the directory under `apps/`.

1. Suspend Flux **first**, or its next reconcile undoes step 2:

   ```sh
   flux suspend kustomization <app>
   flux suspend helmrelease <app>
   flux get kustomization <app>   # SUSPENDED must be True
   ```

2. Stop dumps, so a half-restored database is never dumped or uploaded. Deleting
   the Jobs also stops one that is running:

   ```sh
   kubectl -n default patch cronjob $DB-dump -p '{"spec":{"suspend":true}}'
   for job in $(kubectl -n default get jobs -o name | grep "/$DB-dump-"); do
     kubectl -n default delete $job
   done
   ```

3. Stop the app. Note the replica counts, then scale its Deployments to 0.
4. Restore into a new database and swap it in by name. The old one stays as
   `app_old`, and nothing is changed if the restore fails. The Cluster volume
   needs room for both (`df -h /var/lib/postgresql/data` in the database pod).

   ```sh
   (
     set -eo pipefail
     : "${DB:?set DB to the Cluster name}" "${FILE:?set FILE to the tested dump}"
     pg() { kubectl -n default exec $DB-1 -c postgres -- "$@"; }
     pgin() { kubectl -n default exec -i $DB-1 -c postgres -- "$@"; }
     dump() { kubectl -n default exec pg-restore -- "$@"; }

     # stops here on a missing or damaged file
     dump pg_restore --list "/restore/$FILE" > /dev/null
     dump pg_restore --file=/dev/null "/restore/$FILE"

     old=$(pg psql -d postgres -Atc "select 1 from pg_database where datname = 'app_old'")
     [ -z "$old" ] || { echo "app_old is left from an earlier restore; deal with it first"; exit 1; }
     pg createdb -O app app_new   # fails if left over from an earlier attempt
     dump cat "/restore/$FILE" | pgin pg_restore -d app_new --exit-on-error

     printf '%s;\n' \
       "ALTER DATABASE app WITH ALLOW_CONNECTIONS false" \
       "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE datname = 'app'" \
       "BEGIN" \
       "ALTER DATABASE app RENAME TO app_old" \
       "ALTER DATABASE app_new RENAME TO app" \
       "COMMIT" \
       "ALTER DATABASE app_old WITH ALLOW_CONNECTIONS true" \
       | pgin psql -d postgres -v ON_ERROR_STOP=1 \
       || { pg psql -d postgres -c "ALTER DATABASE app WITH ALLOW_CONNECTIONS true"; exit 1; }

     # per-database settings (step 4b)
     dump pg_restore --create --schema-only -f - "/restore/$FILE" \
       | { grep -E '^ALTER (DATABASE app|ROLE [^ ]+ IN DATABASE app) SET ' || true; } \
       | pgin psql -d postgres -v ON_ERROR_STOP=1
     echo RESTORED
   )
   ```

   - If it does not end with `RESTORED`, find out why before going on. If the
     restore or the swap failed, `app` still holds the old data: `dropdb app_new`
     and retry. If `app` refuses connections (the session died mid-swap), run
     `ALTER DATABASE app WITH ALLOW_CONNECTIONS true`.
   - For the "function ... does not exist" error, replace the
     `dump cat ... | pgin pg_restore ...` line with the `sed` pipeline from
     step 3, ending in `pgin psql -d app_new ...`.

5. Scale the app back up, resume everything, and check that a new dump works:

   ```sh
   flux resume helmrelease <app>
   flux resume kustomization <app>
   kubectl -n default patch cronjob $DB-dump -p '{"spec":{"suspend":false}}'
   kubectl -n default create job $DB-dump-manual --from=cronjob/$DB-dump
   kubectl -n default wait job/$DB-dump-manual --for=condition=complete --timeout=15m
   kubectl -n default logs job/$DB-dump-manual
   ```

   After the next upload time, `kubectl -n default get replicationsource
   $DB-dump` must show a newer LAST SYNC. Once the app is verified, remove the
   old database: `kubectl -n default exec $DB-1 -c postgres -- dropdb app_old`.

### Rebuilding a lost cluster

The CronJob must be suspended before Flux creates it. **Before** bootstrapping,
commit this to `apps/<app>/kustomization.yaml`:

```yaml
patches:
  - target:
      kind: CronJob
      name: <cluster>-dump
    patch: |-
      - op: add
        path: /spec/suspend
        value: true
```

Once the Cluster is ready, do steps 1, 2 (restore the dump volume and mount it),
then "Restoring the real database" steps 1, 3 and 4. The empty database the app
created ends up as `app_old`. Then remove the patch from git and finish with
step 5.
