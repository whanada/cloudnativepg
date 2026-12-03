# pg-portfolio · PostgreSQL observability on Kubernetes

> **Test deployment verified.** Three database instances, synchronous replication, full backup, WAL archiving, timestamp recovery, Prometheus scraping and S3-backed historical metrics have been exercised. The 30-day deletion boundary has not been observed over an actual 30-day period.

## Architecture

```mermaid
flowchart LR
  subgraph Kubernetes cluster
    O[CloudNativePG operator] --> P[Primary]
    O --> R1[Standby 1]
    O --> R2[Standby 2]
    P -->|synchronous streaming| R1 & R2
    P --- D1[(Data PVC)]
    P --- W1[(WAL PVC)]
    R1 --- D2[(Data PVC)]
    R1 --- W2[(WAL PVC)]
    R2 --- D3[(Data PVC)]
    R2 --- W3[(WAL PVC)]
    P & R1 & R2 -->|PostgreSQL statistics| X[pgSCV exporters]
    P & R1 & R2 -->|CloudNativePG metrics| A[Prometheus A]
    P & R1 & R2 -->|CloudNativePG metrics| B[Prometheus B]
    X --> A & B
    A --- SA[Thanos sidecar A]
    B --- SB[Thanos sidecar B]
    SA & SB --> S[(S3 metrics bucket)]
    S --> SG[Thanos Store Gateway]
    C[Thanos Compactor] --> S
    SA & SB & SG --> Q[Thanos Query]
    Q --> G[Grafana dashboard]
  end
```

Three PostgreSQL instances each have separate data and WAL PVCs. The proposed quorum requires one synchronous standby (`ANY 1`) with `dataDurability: required`. If both standbys are unavailable, synchronous writes block; applications need timeouts and retry logic. The operator manages PostgreSQL replication and the read/write service.

## Storage

The test uses the existing `local-path` StorageClass. Local volumes are tied to a node and are not independently replicated; three pods alone do not protect against node or disk loss. In a suitably configured Kubernetes cluster, Longhorn, AWS EBS via its CSI driver, or Ceph RBD via its CSI driver are alternatives. Their provisioning, volume topology, replication, reclaim policy and performance must be reviewed before changing the storage class. A change of class for an existing PVC generally requires a migration, not simply editing this manifest.

## Point-in-time recovery

The Barman Cloud plugin is required to continuously archive WAL and take physical base backups into a dedicated S3 bucket. The draft [backup configuration](kubernetes/backup.yaml) schedules an immediate initial backup and daily backups thereafter, and sets a **30-day recovery-window policy as a test assumption**, separate from metrics retention. Ensure the plugin and a least-privilege `pg-portfolio-backup-s3` Secret exist before applying. The draft [cluster](kubernetes/cluster.yaml) declares the plugin as WAL archiver. In the test cluster, the plugin and bucket-scoped credentials have been provisioned.

```mermaid
flowchart LR
  P[PostgreSQL primary] -->|Continuous WAL archive| S[(S3 backup bucket)]
  P -->|Scheduled physical base backup| S
  S -->|Base backup plus WAL| R[New recovery cluster]
  T[Target timestamp] --> R
  R --> V[Verify recovered data and recovery time]
```

A complete and accessible base backup and an uninterrupted WAL chain are necessary for PITR. The latest recoverable transaction can lag behind live PostgreSQL, especially when a WAL segment has not yet archived. Monitor archiving failures, backup age, storage capacity, and recovery window; conduct isolated restore drills. The [recovery example](kubernetes/recovery-example.yaml) must be edited to select a valid target time and creates a separate cluster; do not apply the example timestamp as-is. A recovered cluster needs a separate archiving destination before enabling ongoing WAL archiving.

The backup bucket is `pg-portfolio-backup-753226848084-us-east-1`; this deployment writes under the `observability-new/` prefix to keep its WAL and backups separate from the earlier cluster. Avoid S3 lifecycle rules that independently delete required backup or WAL objects. FIP means full image: the physical base backup from which archived WAL is replayed to the requested recovery point.

### Restore a base backup and WAL to a timestamp

A test restore recovered a record that was subsequently deleted from the live database. This runbook creates `pg-portfolio-restore` alongside the source, so it requires extra storage and a healthy CloudNativePG operator and Barman plugin. Commands assume `kubectl` points at the intended cluster and the resources are in `pg-portfolio`.

1. Select an explicit target time with a UTC offset, before the unwanted change and within the recoverable window. The archive must contain a completed base backup from before that instant and all WAL required to replay through it. Check scheduled backups and archiving first:

   ```bash
   kubectl -n pg-portfolio get scheduledbackups,backups
   kubectl -n pg-portfolio describe cluster pg-portfolio
   kubectl -n pg-portfolio get objectstore pg-portfolio-backup -o yaml
   ```

   Confirm a successful base backup, recent successful WAL archiving and access to the backup bucket. If the target is later than the last archived WAL, recovery cannot reach it. Do not delete or alter the source cluster to run this drill.

2. Ensure the same namespace has the `pg-portfolio-backup` ObjectStore and its `pg-portfolio-backup-s3` Secret, the Barman plugin is installed, and the restore cluster name does not already exist:

   ```bash
   kubectl -n pg-portfolio get objectstore pg-portfolio-backup
   kubectl -n pg-portfolio get secret pg-portfolio-backup-s3
   kubectl -n pg-portfolio get cluster pg-portfolio-restore
   ```

   The last command should report `NotFound` for a new drill. If recovering in a different Kubernetes cluster, recreate the ObjectStore and securely provide its credentials there; do not copy credential values into Git.

3. Copy `kubernetes/recovery-example.yaml` to a local working file and edit `spec.bootstrap.recovery.recoveryTarget.targetTime`. Replace the example timestamp with the chosen instant, including its offset. Keep `externalClusters[].plugin.parameters.serverName` as `pg-portfolio`, the original archive identity. The operator selects the newest completed base backup before the target and replays archived WAL up to that target; `backupID` can explicitly select a backup if appropriate. Do not point a restored cluster's future WAL archive at the original archive path.

   ```bash
   cp kubernetes/recovery-example.yaml recovery-local.yaml
   # Edit recovery-local.yaml and set targetTime to the desired instant.
   kubectl apply -f recovery-local.yaml
   kubectl -n pg-portfolio get cluster pg-portfolio-restore -w
   ```

4. When the restored cluster is ready, inspect the `pg-portfolio-restore-rw` service, connect using the restored database's authorized credentials, and validate application-specific records against the expected state. Check cluster events and Barman/recovery pod logs if it fails:

   ```bash
   kubectl -n pg-portfolio get cluster,pods,pvc,svc
   kubectl -n pg-portfolio describe cluster pg-portfolio-restore
   kubectl -n pg-portfolio get events --sort-by=.lastTimestamp
   ```

   Record the chosen time, backup used, result and elapsed recovery time. Only redirect applications after validating the restored data and planning cutover. A recovered cluster is a new independent cluster: configure its own backup destination and schedule before relying on it for future recovery. Delete the drill cluster and its volumes only after confirming that they are no longer needed and understanding the storage reclaim policy.

## Metrics and retention

Both Prometheus servers scrape CloudNativePG instance metrics and a pgSCV exporter for each database instance. Prometheus keeps one day locally; its sidecars upload completed two-hour blocks to S3. Configure equal two-hour minimum and maximum block durations and distinct replica labels. Thanos Query deduplicates the replicas; Store Gateway reads S3 history, while exactly one active Compactor enforces 30-day retention on each resolution. Deletion is asynchronous. Verify this end to end rather than using an unrelated S3 lifecycle rule to delete blocks.

The metrics bucket is `pg-portfolio-thanos-753226848084-us-east-1` in `us-east-1`; configure the object store with the top-level prefix `observability-new` to isolate this deployment from the previous cluster. It has public access blocked and SSE-S3 default encryption. The test deployment uses a dedicated bucket-scoped IAM identity. Use a least-privilege AWS identity, avoid root credentials in workloads, and ensure cluster egress can reach S3. Draft bucket-scoped IAM policies for [backups](aws/backup-policy.json) and [Thanos](aws/thanos-policy.json) are included; review and test them before use.

[pgSCV](https://github.com/lesovsky/pgscv) is the requested exporter; its upstream README says it is archived and unmaintained. Evaluate its image provenance, PostgreSQL compatibility, privileges, and maintenance risk before wider use. The [Grafana dashboard JSON](grafana/pg-portfolio.json) is installed in the existing Grafana with a healthy Thanos Query datasource; all 12 queries returned live data during the test. On another cluster, import it and select a Prometheus-compatible datasource backed by Thanos Query. Select a Prometheus-compatible datasource such as Thanos Query when importing.

### Access and installation

Run the scripts from this repository with `kubectl` and Helm pointed at the intended cluster. The cluster must have a default or explicitly selected `local-path` StorageClass, cert-manager, and the Prometheus Operator. Review `kubernetes/cluster.yaml`, `kubernetes/backup.yaml`, `kubernetes/monitoring/stack.yaml`, and the bucket-scoped IAM policies before using a different account or environment.

Provision three Secrets in `pg-portfolio` using a secret manager or another secure mechanism: `pg-portfolio-backup-s3` with keys `ACCESS_KEY_ID` and `ACCESS_SECRET_KEY`; `pgscv-role` as a `kubernetes.io/basic-auth` Secret with username `pgscv` and a generated password; and `thanos-s3` with the Thanos object-store YAML under key `objstore.yml`. Do not put the values in Git or shell history. The two AWS identities need their respective bucket-scoped IAM policy. EKS workload identity or another managed identity is preferable where available; the test cluster uses scoped IAM user access keys, which need rotation.

```bash
./scripts/install-operator.sh
./scripts/install-database.sh
./scripts/install-monitoring.sh
./scripts/check-database.sh
kubectl -n pg-portfolio port-forward svc/thanos-query 9090:9090
```

Thanos Query is available locally at `http://localhost:9090` while the port-forward runs. Connect Grafana to the Thanos Query service and import the dashboard JSON. The existing deployment stores Prometheus blocks as UID/GID 65532 so the sidecar can hard-link them; when migrating pre-existing Prometheus volumes created under different users, correct ownership before rollout.

## Secrets and version control

Never commit AWS keys, database passwords, kubeconfig files, generated Secret manifests, or local recovery files. Supply credentials through a secret manager or a local, untracked mechanism. Before committing, inspect the staged diff and scan for secrets. Commit only after the deployment, monitoring, S3 shipping and a point-in-time restore have been validated; merge to `main` after those checks pass.

## Deployment and validation status

- `scripts/install-operator.sh`, `scripts/install-database.sh` and `scripts/install-monitoring.sh` are provided; they require cert-manager, the Prometheus Operator and separately provisioned Secrets. Validate the existing operator version and chart ownership before reusing these scripts on another cluster.
- On the test cluster, three instances and six database PVCs are ready. The first base backup completed and WAL was archived. A recovery drill restored a record from before its deletion. Both Prometheus replicas and sidecars are running, and all three database and exporter targets were observed healthy.
- The pgSCV services currently target instance names `pg-portfolio-1`, `-2` and `-3`. If an instance is replaced with a different name, update the exporter and Service manifests; automatic reconciliation of exporter targets has not been implemented.
- Both sidecars uploaded two-hour blocks to S3. A query against the Store Gateway alone returned three-hour-old database metrics. The compactor is configured for 30 days at every resolution; deletion after 30 days has not been observed yet.
- The dashboard was imported into the existing Grafana and its Thanos datasource health check passed.

## References

- [CloudNativePG replication](https://cloudnative-pg.io/docs/1.31/replication/) and [monitoring](https://cloudnative-pg.io/docs/1.29/monitoring/)
- [pgSCV](https://github.com/lesovsky/pgscv)
- [Thanos sidecar](https://thanos.io/tip/components/sidecar.md/) and [compactor](https://thanos.io/tip/components/compact.md/)
