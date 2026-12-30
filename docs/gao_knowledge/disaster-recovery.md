# Gao Knowledge recovery drill

Run the [operator runbook](operator-runbook.md) recovery checks against disposable local services. The [drill](../../scripts/test/gao_disaster_recovery.exs) uses the repository migrations, signed S3 requests and a fresh BEAM process for each recovery.

## Run

Use a non-root Unix account with the project dependencies installed and matching PostgreSQL server and client tools. The drill was tested with PostgreSQL 16.2. Put `initdb`, `pg_ctl`, `createdb`, `pg_dump` and `pg_restore` on the path. Reserve loopback port 56183 for the duration of the drill. From the umbrella root, run

```sh
MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_disaster_recovery.exs
```

The parent compiles once and launches each child with `--no-compile --no-start`. Each PostgreSQL cluster binds only to 127.0.0.1 on port 56183 and requires a fresh SCRAM password. The drill creates `gao_knowledge_drill` on each new cluster. It checks the database, role, server address and port before migrations or recovery checks. The S3 listeners use ephemeral loopback ports. The backup server has separate ESS metadata, bytes, IAM and credentials.

The private temporary directory holds the drill credentials, snapshots and database dump. The script removes it on normal exit and on raised errors. After an interruption, check for a remaining drill cluster before retrying.

## Acceptance

1. Seed three visible files, a hidden file and a file outside the configured prefix. A 129 × 64 KiB attachment crosses the 8 MiB block boundary. The attachment upload and independent SHA-256 checks use streams. An edit with a stable request ID creates a PostgreSQL receipt before backup.
2. After the service VM stops, dump PostgreSQL and copy the complete cold ESS root. Remove the original service root and database cluster.
3. Recover content into a new database and empty ESS using read-only access to the backup server. Match the manifest digest, bundle, creation time, file count and byte count against the original report. Restore must write three files, then reuse all three on retry. With a missing file and an extra key it must reject the destination and leave both paths unchanged. After removing the extra key it must write one and reuse two. Verify the exact inventory, SHA-256, sample MIME type, metadata and tags, a complete scan and local search.
4. Stop the backup server. Restore the dump into a fresh cluster and copy the cold ESS snapshot to its original absolute path. The backend ID includes this path. Keep the original node identity, ESS master key, revision signing secret and bundle settings. Check the saved scan identity, sync epoch, signature, search projection, IAM, namespace and all five objects before another scan. The expected `InvalidAccessKeyId` warning is the negative IAM check for HTTP 403.
5. Replay the same edit and compare the operation ID, signed revision and stored receipt. A conflicting request sharing its ID must fail without changing the inventory. Finish with another complete scan and search.

Require exit code zero and the final `Gao Knowledge disaster recovery passed` line. Record the snapshot ID, totals and `elapsed_ms` values with the tested revision.

## Local evidence on 2026-12-30

The drill passed on Elixir 1.18.4, OTP 28, PostgreSQL 16.2, ESS and SDK 0.10.11, Concord 3.3.1 and Gaoxy HTTP 0.16.10. A minimal Mix project loaded precompiled umbrella modules from the streaming upload test build at `495022d` and ran the repository migrations. Parent and child invocations used real Mix with one scheduler per VM. A test probe supplied 2 GiB capacity to Gaoxy because the workspace lacked a cgroup mount. The drill passed with conflicting inherited connection settings including `PGHOSTADDR`, `PGSERVICE`, `PGOPTIONS` and `DATABASE_URL`.

Snapshot `d087ac2a129dfd868b61b033eab571b6f2c6e9bb5b8882b8b6f970593c4bfb97` contained three files totaling 8,454,192 bytes. All three visible objects matched after content recovery. All five source objects matched after coordinated recovery. The snapshot and temporary keys were discarded.

| Check | Elapsed |
|---|---:|
| Export to independent ESS | 3,518 ms |
| Verify | 313 ms |
| Restore, 3 written | 811 ms |
| Retry, 3 reused | 303 ms |
| Resume, 1 written and 2 reused | 427 ms |
| PostgreSQL dump and cold ESS copy | 99 ms |
| Coordinated recovery | 5,698 ms |

Content restore includes verification and readback. Coordinated recovery includes cluster initialization, copying, database restore, VM startup, validation and shutdown. These timings cover a small synthetic dataset on a single host with temporary memory-backed storage. Production readiness still requires an independently stored backup, the assembled release with its deployment identity, representative volumes and storage latency. External index recovery, distributed failover, live traffic cutover and production RPO/RTO remain outside this drill.

A second run with the updated storage modules and listener also passed.
The new snapshot held the same 3 files and 8,454,192 bytes. Content restore
took 454 ms, the idempotent retry took 143 ms, and coordinated recovery
took 5,574 ms. The same checks ran against freshly initialized clusters.
