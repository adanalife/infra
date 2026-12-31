"""CNPG `pg` cluster — PITR-capable Postgres (CloudNativePG + barman-cloud).

The declarative replacement for the hand-rolled `postgres` StatefulSet: a
single-instance CNPG Cluster per env with continuous WAL archiving + daily
base backups to a dedicated S3 bucket via the barman-cloud plugin. RPO is
bounded by `archive_timeout` (5min); disaster recovery is a recovery-bootstrap
manifest against the ObjectStore, not a dump restore. HA is a non-goal —
one node, so `instances: 1`; the win is PITR.

Apps reach it as `pg-rw`. Its data arrived via CNPG's native logical import
(`bootstrap.initdb.import`, microservice) from the legacy `postgres`
StatefulSet, which no cnpg env renders any more. `bootstrap` is read only when
a cluster is created, so on a live cluster either form is inert.

Where `env.postgres_recovery_bootstrap` is on, the spec instead bootstraps by
recovering from the cluster's own archive, which is what makes a lost volume
rebuildable from git: bump `env.postgres_wal_generation`, re-synth, delete what
is left of the Cluster, and the one Argo creates restores from generation N-1
and archives to N. Where it is off, the spec still carries the import, and a
fresh bootstrap fails on its missing source.

Emitted where `env.cnpg` is on (stage-1, prod-1). Objects:

  * ExternalSecret `pg-app-creds` — the same SSM credentials the legacy
    Secret renders, re-shaped as `kubernetes.io/basic-auth` (CNPG's app-user
    secret format). Also the password source for the import's externalCluster
    (same user owns the DB, so pg_dump over the wire just works).
  * ExternalSecret `postgres-wal-s3` — barman's S3 credentials, from the
    terraform-owned `/k8s/postgres/wal-s3-credentials` parameter.
  * ObjectStore — the barman-cloud plugin's S3 target. The Cluster's plugin
    reference carries a versioned `serverName` (`pg-<env>-v1`): a future
    re-bootstrap into the same bucket bumps it so old and new WAL timelines
    never interleave.
  * Cluster `pg` — pinned `standard`-flavor image (bundles pgvector),
    2Gi limit + bounded maintenance memory: the import rebuilds the
    frame_embeddings HNSW index, the exact operation that OOM-killed prod
    at 1Gi (2026-06-15).
  * ScheduledBackup — daily base backup; WAL segments stream continuously
    regardless.
  * ConfigMap `pg-table-stats` — one custom exporter query over
    `pg_stat_user_tables`, so "is this table read by sequential scan" is a
    PromQL question (`cnpg_pg_stat_user_tables_*`) instead of a psql session.
"""

from __future__ import annotations

import cdk8s
from constructs import Construct

from adanalife_k8s.config import EnvConfig
from adanalife_k8s.eso import templated_external_secret
from adanalife_k8s.naming import meta_labels
from adanalife_k8s.priority import PROD_STREAM

CLUSTER_NAME = "pg"  # services pg-rw / pg-ro; apps repoint DATABASE_HOST here
APP_CREDS_SECRET = "pg-app-creds"
WAL_S3_SECRET = "postgres-wal-s3"
OBJECT_STORE_NAME = "pg-store"

# The barman-cloud CNPG-I plugin's registered name (the operator side is the
# `plugin-barman-cloud` platform Helm component in cnpg-system).
_BARMAN_PLUGIN = "barman-cloud.cloudnative-pg.io"

# Pinned exact build of the CNPG `standard` image flavor — PG18 (the cutover
# import is a logical dump/restore, so it crosses the major from the live
# pgvector/pg16 server for free), `standard` because it bundles pgvector (verify
# bundled pgvector >= the live extversion before each env's cutover; live is
# 0.8.2 on PG 16.14).
_IMAGE = "ghcr.io/cloudnative-pg/postgresql:18.6-202608240816-standard-bookworm"

# The application database and its owning role. The password lives in SSM
# (rendered by ESO into pg-app-creds); the names are plain config — CNPG's
# initdb/import spec takes them as literals, so they can't ride in a Secret.
_DB_NAME = "tripbot"
# The externalClusters entry a recovery bootstrap reads: this cluster's own
# S3 archive, one generation back.
_RECOVERY_SOURCE = "pg-archive"
_DB_OWNER = "tripbot"

TABLE_STATS_CONFIGMAP = "pg-table-stats"
# The operator's own query set. Its webhook adds this entry to any Cluster that
# lacks it, and the list is compared whole, so the Cluster names it first.
_DEFAULT_QUERIES_CONFIGMAP = "cnpg-default-monitoring"

# Per-table scan counters for the application database. A table that needs an
# index shows as seq_tup_read climbing far faster than idx_tup_fetch on a
# table whose live_tuples is large; small tables scan sequentially by design.
_TABLE_STATS_QUERIES = f"""\
pg_stat_user_tables:
  query: |
    SELECT current_database() AS datname
      , schemaname
      , relname
      , seq_scan
      , seq_tup_read
      , COALESCE(idx_scan, 0) AS idx_scan
      , COALESCE(idx_tup_fetch, 0) AS idx_tup_fetch
      , n_live_tup AS live_tuples
    FROM pg_catalog.pg_stat_user_tables
  target_databases:
    - {_DB_NAME}
  metrics:
    - datname:
        usage: "LABEL"
        description: "Name of the database"
    - schemaname:
        usage: "LABEL"
        description: "Name of the schema"
    - relname:
        usage: "LABEL"
        description: "Name of the table"
    - seq_scan:
        usage: "COUNTER"
        description: "Number of sequential scans started on the table"
    - seq_tup_read:
        usage: "COUNTER"
        description: "Number of live rows read by sequential scans"
    - idx_scan:
        usage: "COUNTER"
        description: "Number of index scans started on the table"
    - idx_tup_fetch:
        usage: "COUNTER"
        description: "Number of live rows fetched by index scans"
    - live_tuples:
        usage: "GAUGE"
        description: "Estimated number of live rows"
"""

# SSM parameter paths, terraform-owned: the credentials in each env's
# secrets.tf, the WAL keys in modules/env-base/postgres-wal.tf.
_CREDS_SM = "/k8s/postgres/credentials"
_WAL_SM = "/k8s/postgres/wal-s3-credentials"


def _meta(name: str, ns: str | None, labels: dict) -> dict:
    meta: dict = {"name": name, "labels": labels}
    if ns:
        meta["namespace"] = ns
    return meta


def _server_name(env: EnvConfig, generation: int) -> str:
    return f"pg-{env.name}-v{generation}"


def _bootstrap(env: EnvConfig, generation: int) -> dict:
    """The Cluster's `bootstrap` + `externalClusters`: where a new cluster's
    data comes from."""
    if not env.postgres_recovery_bootstrap:
        return {
            "bootstrap": {
                "initdb": {
                    "database": _DB_NAME,
                    "owner": _DB_OWNER,
                    "secret": {"name": APP_CREDS_SECRET},
                    # One-shot logical import from the legacy Service.
                    # microservice type = just this database, dumped and
                    # restored with its owner's own creds.
                    "import": {
                        "type": "microservice",
                        "databases": [_DB_NAME],
                        "source": {"externalCluster": "legacy"},
                    },
                }
            },
            "externalClusters": [
                {
                    "name": "legacy",
                    # Same-namespace lookup, like the backup CronJob's
                    # --host=postgres.
                    "connectionParameters": {
                        "host": "postgres",
                        "user": _DB_OWNER,
                        "dbname": _DB_NAME,
                    },
                    "password": {
                        "name": APP_CREDS_SECRET,
                        "key": "password",
                    },
                }
            ],
        }
    return {
        "bootstrap": {
            # No recoveryTarget: replay to the end of the archive, which is
            # the newest state that reached S3. A point-in-time restore adds
            # a recoveryTarget by hand.
            "recovery": {
                "source": _RECOVERY_SOURCE,
                "database": _DB_NAME,
                "owner": _DB_OWNER,
                # Re-applies the app user's password from SSM after the
                # restore, so apps keep connecting with what they hold.
                "secret": {"name": APP_CREDS_SECRET},
            }
        },
        "externalClusters": [
            {
                "name": _RECOVERY_SOURCE,
                "plugin": {
                    "name": _BARMAN_PLUGIN,
                    # Both declared for the reason the Cluster's own plugin
                    # entry declares `enabled`: the webhook stamps them, and
                    # the list is compared whole.
                    "enabled": True,
                    "isWALArchiver": False,
                    "parameters": {
                        "barmanObjectName": OBJECT_STORE_NAME,
                        # The generation before the one this cluster
                        # archives to. At generation 1 there is none, so the
                        # source is the live archive itself: a rebuild that
                        # skips the bump restores the data and then cannot
                        # archive, which the WAL alerts report.
                        "serverName": _server_name(env, max(generation - 1, 1)),
                    },
                },
            }
        ],
    }


class CnpgCluster(Construct):
    def __init__(self, scope: Construct, *, env: EnvConfig):
        super().__init__(scope, CLUSTER_NAME)
        ns = env.data_ns or None
        labels = meta_labels(CLUSTER_NAME)

        # --- pg-app-creds: the SSM {user,password} as a basic-auth Secret ---
        # CNPG expects the app-user secret as kubernetes.io/basic-auth with
        # username/password keys. Same credentials as the legacy
        # postgres-secret — no password change rides this migration.
        templated_external_secret(
            self,
            "app-creds",
            "pg-app-creds",
            ns,
            labels,
            target=APP_CREDS_SECRET,
            secret_type="kubernetes.io/basic-auth",
            data=[
                ("username", _CREDS_SM, "user"),
                ("password", _CREDS_SM, "password"),
            ],
            template={
                "username": "{{ .username }}",
                "password": "{{ .password }}",
            },
        )

        # --- postgres-wal-s3: barman's S3 credentials ---
        templated_external_secret(
            self,
            "wal-s3-credentials",
            "postgres-wal-s3-credentials",
            ns,
            labels,
            target=WAL_S3_SECRET,
            data=[
                ("ACCESS_KEY_ID", _WAL_SM, "ACCESS_KEY_ID"),
                ("SECRET_ACCESS_KEY", _WAL_SM, "SECRET_ACCESS_KEY"),
                ("REGION", _WAL_SM, "REGION"),
            ],
            template={
                "ACCESS_KEY_ID": "{{ .ACCESS_KEY_ID }}",
                "SECRET_ACCESS_KEY": "{{ .SECRET_ACCESS_KEY }}",
                "REGION": "{{ .REGION }}",
            },
        )

        # --- ObjectStore: the barman-cloud S3 target ---
        store = cdk8s.ApiObject(
            self,
            "object-store",
            api_version="barmancloud.cnpg.io/v1",
            kind="ObjectStore",
            metadata=_meta(OBJECT_STORE_NAME, ns, labels),
        )
        store.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    "configuration": {
                        # The bucket name is derivable public config (it
                        # follows the account naming scheme); access needs the
                        # SSM-held keys.
                        "destinationPath": f"s3://adanalife-{env.name}-postgres-wal/",
                        "s3Credentials": {
                            "accessKeyId": {
                                "name": WAL_S3_SECRET,
                                "key": "ACCESS_KEY_ID",
                            },
                            "secretAccessKey": {
                                "name": WAL_S3_SECRET,
                                "key": "SECRET_ACCESS_KEY",
                            },
                            "region": {"name": WAL_S3_SECRET, "key": "REGION"},
                        },
                        "wal": {"compression": "gzip"},
                        "data": {"compression": "gzip"},
                    },
                    # barman owns object expiry; the bucket's terraform
                    # lifecycle only cleans noncurrent versions + aborted
                    # multipart uploads.
                    "retentionPolicy": "30d",
                },
            )
        )

        # --- pg-table-stats: the custom exporter query ---
        # `cnpg.io/reload` makes the operator re-read the queries on an edit,
        # with no instance restart.
        queries = cdk8s.ApiObject(
            self,
            "table-stats",
            api_version="v1",
            kind="ConfigMap",
            metadata=_meta(
                TABLE_STATS_CONFIGMAP, ns, {**labels, "cnpg.io/reload": "true"}
            ),
        )
        queries.add_json_patch(
            cdk8s.JsonPatch.add("/data", {"queries": _TABLE_STATS_QUERIES})
        )

        # --- Cluster: single instance ---
        generation = env.postgres_wal_generation
        cluster = cdk8s.ApiObject(
            self,
            "cluster",
            api_version="postgresql.cnpg.io/v1",
            kind="Cluster",
            metadata=_meta(CLUSTER_NAME, ns, labels),
        )
        cluster.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    "instances": 1,
                    "imageName": _IMAGE,
                    # prod's database must not be preemptible by the prod
                    # pods on it.
                    **(
                        {"priorityClassName": PROD_STREAM}
                        if env.name == "prod-1"
                        else {}
                    ),
                    # Inherited by the instance pods, where grafana-k8s-
                    # monitoring's annotationAutodiscovery picks them up. 9187
                    # is CNPG's built-in exporter (the postgres container's
                    # `metrics` port): ~150 native metrics plus the barman
                    # plugin's backup timestamps — feeds the pitr-health
                    # alert group.
                    "inheritedMetadata": {
                        "annotations": {
                            "prometheus.io/scrape": "true",
                            "prometheus.io/port": "9187",
                        }
                    },
                    "monitoring": {
                        "customQueriesConfigMap": [
                            {"name": _DEFAULT_QUERIES_CONFIGMAP, "key": "queries"},
                            {"name": TABLE_STATS_CONFIGMAP, "key": "queries"},
                        ]
                    },
                    "storage": {
                        "size": env.postgres_size,
                        **(
                            {"storageClass": env.postgres_storage_class}
                            if env.postgres_storage_class
                            else {}
                        ),
                    },
                    "resources": {
                        "requests": {"cpu": "100m", "memory": "256Mi"},
                        # Same OOM story as the legacy container: the HNSW
                        # index build on frame_embeddings needs the headroom.
                        "limits": {"memory": "2Gi"},
                    },
                    "postgresql": {
                        "parameters": {
                            # WAL segments ship at least this often even when
                            # write volume is low — this bound IS the RPO.
                            "archive_timeout": "5min",
                            # Bounded on-disk HNSW build (the anti-OOM
                            # settings the 2026-06-15 incident taught): the
                            # import rebuilds the frame_embeddings index.
                            "maintenance_work_mem": "128MB",
                            "max_parallel_maintenance_workers": "0",
                        },
                    },
                    "plugins": [
                        {
                            "name": _BARMAN_PLUGIN,
                            # The CRD defaults this to true and `plugins` is an
                            # atomic list (no x-kubernetes-list-type), so the whole
                            # array is compared element-for-element: omitting a field
                            # the apiserver then stamps makes the live array differ
                            # from ours and leaves the -data Applications OutOfSync
                            # forever, with an empty diff because every OTHER
                            # defaulted field lands in a map and merges away. Declare
                            # it so the two arrays match exactly.
                            "enabled": True,
                            "isWALArchiver": True,
                            "parameters": {
                                "barmanObjectName": OBJECT_STORE_NAME,
                                # Versioned so a re-bootstrap into the same
                                # bucket can bump to -v2 instead of
                                # interleaving WAL histories. (The CRD rejects
                                # serverName on the ObjectStore side.)
                                "serverName": _server_name(env, generation),
                            },
                        }
                    ],
                    **_bootstrap(env, generation),
                },
            )
        )

        # --- ScheduledBackup: daily base backup at 04:00 UTC ---
        backup = cdk8s.ApiObject(
            self,
            "scheduled-backup",
            api_version="postgresql.cnpg.io/v1",
            kind="ScheduledBackup",
            metadata=_meta("pg-daily", ns, labels),
        )
        backup.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    # CNPG cron has a leading seconds field (not 5-field
                    # CronJob syntax): daily at 04:00:00 UTC.
                    "schedule": "0 0 4 * * *",
                    "cluster": {"name": CLUSTER_NAME},
                    "method": "plugin",
                    "pluginConfiguration": {"name": _BARMAN_PLUGIN},
                    # First base backup right after bootstrap instead of
                    # waiting for the 04:00 slot — WAL archiving alone can't
                    # restore without a base to replay onto.
                    "immediate": True,
                    "backupOwnerReference": "self",
                },
            )
        )
