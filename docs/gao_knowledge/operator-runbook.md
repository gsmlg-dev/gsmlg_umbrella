# Gao Knowledge operator runbook

Gao Knowledge serves Open Knowledge Format (OKF) bundles from embedded ExStorageService (ESS). S3 keys and object bytes, including Markdown frontmatter, are authoritative. PostgreSQL stores searchable projections and durable state for operations, scans, and migration. Each bundle maps to one bucket and an exact key prefix.

## Bootstrap and start

From the repository root, in the supported Elixir/OTP and Node environment, prepare the pinned ESS core and S3 listener before resolving Mix dependencies. Devenv, CI, and the Docker builders call the same bootstrap script. The script reads `ess-source.lock`, validates the repository and commit, and requires a clean `.ess-source` checkout. An OTP release already contains the built applications.

```sh
bash scripts/bootstrap_ess.sh
mix deps.get
mix npm.ci
MIX_ENV=prod mix release gsmlg_umbrella
```

Add the following to the site's full TOML file selected by `GSMLG_CONFIG_PATH`. Leave the existing `[storage]` and `[gao_note].storage_path` settings in place so the legacy inventory can read its original objects. `enabled` defaults to `false`.

```toml
[gao_knowledge]
enabled = true
namespace_policy = "dedicated-bucket"
data_root = "/var/lib/gao-knowledge"
listener_ip = "127.0.0.1"
listener_port = 9030
scan_interval_ms = 30000
scan_page_size = 100
semantic_index = false

[[gao_knowledge.bundles]]
id = "team"
bucket = "gao-knowledge-team"
prefix = "docs/"
```

- Supply `ESS_MASTER_KEY` through the service's secret configuration. Generate 32 random bytes, Base64-encode them, and preserve the same key through restarts and restores. Keep the key out of TOML, build arguments, shell history, and logs. ESS uses it for credentials. A malformed or missing key prevents startup when Gao Knowledge is enabled.
- Mount a persistent, writable, absolute `data_root`. Preserve `metadata/` for Concord, `cas/` for content and `cas/tmp/` for staging, and `ra/` together. Keep `cas/` and `cas/tmp/` on the same filesystem for atomic publication. Keep the release node name stable because Concord uses `node()` as its persistent replica identity. The release template derives `RELEASE_NODE` from the release name and `${HOSTNAME}`. Set a stable, resolvable service hostname and use one release process per ESS root. The host runs one persistent Concord instance for ESS and keeps the existing `Concord.Local` store for PTY state.
- Define at least one bundle and explicitly opt in to `namespace_policy = "dedicated-bucket"` when enabling Gao Knowledge. Use buckets dedicated to knowledge, separate from the legacy storage namespace and any application's flat S3 bucket. Bundle IDs must be unique. Use `prefix = ""` for the whole bucket or a prefix ending in `/`. Prefixes in the same bucket must be disjoint. A file named `manual.md` in the example still has the S3 key `docs/manual.md`. Separate buckets are appropriate for independent S3 list access.
- The listener requires signed S3 requests and serves HTTP. Keep the loopback default for local use. For trusted remote clients, bind a private interface or terminate TLS at a private proxy that preserves the signed host and request path. Use a path-style S3 client with the endpoint and signing region `us-east-1`. Keep IAM provisioning and release RPC available only to operators.

Run the release's additive SQL migrations before starting the upgraded application. The migration command opens the Repo and performs schema work without starting the ESS host or copying objects. Start the release with the service manager and confirm the listener answers `/health/ready`, then provision and test the bucket before handing it to clients.

```sh
./bin/gsmlg_umbrella migrate
curl --fail --silent --show-error http://127.0.0.1:9030/health/ready
```

### Provision bucket and client access

Use the trusted release console or `./bin/gsmlg_umbrella rpc` to call ESS IAM on the running node. For a dedicated provisioning identity, create a user with `ExStorageService.IAM.User.create_user/1`, create a policy with `ExStorageService.IAM.Policy.create_policy/2`, attach it with `ExStorageService.IAM.Policy.attach_policy/2`, and issue a key with `ExStorageService.IAM.AccessKey.create_access_key/1`. The provisioning policy can grant `s3:CreateBucket` to `arn:aws:s3:::gao-knowledge-team`. The returned `secret_access_key` is shown at creation. Have the provisioning expression place it directly in your secret store, or write it to an exclusive file inside a pre-existing service-owned `0700` directory, set the file to `0600`, and remove it after transfer. Return only `:ok` from RPC and keep real keys out of command arguments and console output. For additional IAM examples, see the signed-listener contract test. [gao_knowledge_ess.exs](../../scripts/test/gao_knowledge_ess.exs)

With the provisioning credentials in a protected S3 profile, create the configured bucket using a signed request. Retire the temporary access key using `ExStorageService.IAM.AccessKey.deactivate_key/1` when provisioning is complete.

```sh
aws --profile gao-provisioner --region us-east-1 \
  --endpoint-url http://127.0.0.1:9030 s3api create-bucket --bucket gao-knowledge-team
```

Before granting write access, check the bucket policy using the configured bundle ID. HTTP listener readiness and bucket namespace status are independent. An active policy protects subsequent bucket generations and retains all previously reserved prefix directories for that bucket name.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["namespace-status", "team"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["namespace-validate", "team"]))'
```

For an existing bucket, take a recoverable backup and pause writers before the configuration upgrade. The host validates the bucket before the signed listener starts. If existing keys conflict, the policy stays pending and blocks publication of visible heads. Reads, listing, and deletes that do not expose conflicting versions remain available under normal authorization. Invalid configured directory reservations fail startup unless the required reservations are already durably fenced. Review the paths from `namespace-validate`. Preserve the conflicting bytes and have the data owner resolve file/directory conflicts, incompatible names, case or Unicode aliases, and trailing-slash keys. If a key must be moved, stage its bytes outside the pending bucket and verify the copy before removing the old object. Recheck and explicitly activate after remediation.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["namespace-enable", "team"]))'
```

Direct S3 PUT, COPY and multipart completion reject filesystem conflicts. Use ordinary file keys and create directories through descendants. A trailing-slash object key is rejected even when its payload is empty. A write at a configured prefix directory or one of its ancestors is rejected even before the bundle has files. The visible namespace follows delete markers and current heads. Deleting a retained version can be rejected if it would make a conflicting older head visible.

Issue separate credentials for readers and writers. Give readers `s3:ListBucket` on the named bucket if they need listing and `s3:GetObject` on the permitted object ARN, such as `arn:aws:s3:::gao-knowledge-team/docs/*`. Bucket listing is a bucket-level permission. Give writers only the needed object actions, such as `s3:PutObject` and `s3:DeleteObject`. A copy also needs read access to its source, and multipart abort needs `s3:AbortMultipartUpload`. Add `s3:GetObjectVersion` for clients that must retrieve retained versions. Confirm that a reader gets access-denied for PUT and that another bucket's keys are denied. Use freshly read revisions for edits after a restore or signing-key change. With versioning enabled, a continuation can read a retained immutable version. If ESS can no longer locate that version, or the unversioned head changed, MCP returns `version_unavailable`.

## Staging checks

Use a disposable PostgreSQL database and separate storage roots and credentials. The network contract test starts real ESS with a temporary root and ephemeral loopback port. The flow test also starts its own ESS and requires a migrated test database whose name starts with `gao_knowledge_`. Point PostgreSQL settings at the staging test server before running these commands.

```sh
export MIX_ENV=test
export POSTGRES_DB=gao_knowledge_staging
SKIP_SANDBOX_POOL=true mix ecto.create
SKIP_SANDBOX_POOL=true mix ecto.migrate
mix run --no-start scripts/test/gao_knowledge_ess.exs
SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_knowledge_flow.exs
```

On the assembled staging release, create the bucket and exercise signed List, Head, Get, Put, Copy, Delete, and multipart completion. Use `index.md` and `index/image.png` with a link from a different document. The supporting directory removes only the last `.md` and applies to reserved index and log files at every depth. Confirm the admin page at `/gao_knowledge` shows the supporting directory and projected links after a completed scan. Delete the Markdown file and confirm its supporting file and the other reference remain usable. Restart with the same node name and data root, then confirm signed credentials, policy status, bucket contents, and Concord.Local-backed PTY behavior.

Initialize an authenticated MCP session at the admin endpoint `/mcp/gao_knowledge`. It uses the existing admin Guardian bearer token or GaoNote MCP service API key. Verify that `tools/list` returns exactly `knowledge.read` and `knowledge.edit`, that unauthenticated requests are rejected, and that an unknown bundle cannot be accessed. Read a file and edit it from two independent sessions using the same initial revision. Expect one commit and one conflict. Replaying the winner's exact request with the same request ID must recover its receipt. Rehearse the offline migration below with a separate staging destination and representative legacy attachments, labels, and deleted notes before scheduling a cutover.

## Routine operations and limits

Run operator calls through RPC against the running release. `eval` and a separate Mix process can start or contend with infrastructure from the live release. The local equivalent is `mix gao_knowledge <arguments>` in a standalone development instance with its own database, listener, and data root. Check the returned `{:ok, ...}` or `{:error, ...}` before advancing. `IO.inspect/1` prints the return value and can exit successfully even for an application error.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["status"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["status", "team"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["scan", "team"]))'
```

`status` without a bundle shows the migration mode, active or target bundle, phase, and item counts. Bundle status shows the scan phase, `last_completed_at`, scan error, pending operations or refreshes, and semantic backlog. `scan` forces one bounded advance and reports `:more` while work remains. The background worker resumes from durable progress and starts periodic fresh passes. Check for a new `last_completed_at` and resolve scan errors before assessing freshness. Missing objects are confirmed against the current store only after a full listing. Direct S3 writes converge to the latest committed state after scans and work finish. Scans record the observed current state and may miss intermediate writes. If an edit returns `operation_pending`, retry with the same actor, bundle, path, expected revision, edits, and request ID. On a conflict, re-read before preparing a new edit.

| Surface | Current limit or behavior |
|---|---|
| `knowledge.read` | Existing UTF-8 text without NUL. At most 16 MiB per source file. Defaults to 200 lines and 64 KiB per reply, with ceilings of 10,000 lines and 256 KiB. Use the returned cursor on its own with the original bundle and path. |
| `knowledge.edit` | At most 100 exact replacements and 256 KiB combined `old_text` and `new_text`. Both source and result are limited to 4 MiB. Use S3 for creation, full replacement, binaries, or larger files. |
| Text projection | Markdown over 4 MiB gets a `projection_limit` diagnostic and remains available through S3. Malformed frontmatter remains stored and can be repaired as text. |
| Admin file operations | Upload and download are bounded to 32 MiB. Uploads and copies create new paths. Delete removes one file. A move uses copy followed by delete, changes the path identity, and can leave links needing repair. |
| Portable ZIP | One-volume ZIP with UTF-8 paths, stored or deflated data, a limit of 20,000 entries, and separate 128 MiB archive and expanded-byte limits. Dot-prefixed paths are excluded. Unsafe paths, incompatible names, duplicate or case-folded path collisions, and symlinks are rejected. |

Local text search uses the projections and remains available with `semantic_index = false`. To use the existing optional semantic provider, set `semantic_index = true` under `[gao_knowledge]` and supply `[gao_note].index_url` and `[gao_note].search_url`. Configure the existing `search_token` when required and protect it as a secret. Index requests use a revision-specific document ID. An accepted delivery is retried and only a completed delivery is marked ready. Search filters hits against the current projected revision, so stale provider records cannot appear as current results. The documented provider API has no delete operation. Old provider records may remain and need provider-side retention management. Provider behavior in production is unqualified.

## Back up, restore, and rebuild

Take a coordinated backup with writers and background jobs quiesced. Preserve the full ESS data root, the PostgreSQL database, the deployment configuration and secret references, the original `ESS_MASTER_KEY`, and the release/node identity. Include legacy S3 objects and their managed-storage manifests while migration or legacy compatibility needs them. Keep migrations, durable operation intents and receipts, migration mappings and checkpoints, and retained audit and sync records in the database backup. Restore the matching ESS and database snapshots into an isolated instance using the same node identity as planned for recovery. Before restoring service, compare sample key inventories and byte digests and check IAM, an old operation receipt, and migrated identity lookups where applicable.

A portable archive is useful for transferring current visible OKF paths and bytes. For an export, pause writes through S3, MCP, and admin for the entire bundle. Before importing, protect the destination from other writers and provision its bucket. Use a new path for each export in a protected directory on the release host. ZIP imports preserve paths and content bytes, infer the content type from the filename, and report `written`, `conflicts`, and `rejected`. An `{:ok, ...}` report can contain conflicts and partial success. Compare source and destination paths and digests before accepting the transfer. The archive excludes S3 version history and metadata, dot paths, and durable database state. Retain a full backup for recovery.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["export", "team", "/var/backups/gao-knowledge/team.zip"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["import", "restore-test", "/var/backups/gao-knowledge/team.zip"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["rebuild", "team"]))'
```

`rebuild` clears a bundle's file, link, and index projections and resets scan progress while preserving object bytes, operation intents and receipts, and migration mappings. Search and diagnostics may be incomplete until a new scan finishes. Monitor the bundle status, then compare representative S3 objects, projected links, and search hits. Leave the durable tables in place.

## Offline GaoNote migration

The durable migration state names one target bundle and controls legacy writes for the whole Repo. Multiple configured Gao Knowledge bundles do not create independent legacy migrations. Schedule an outage for all legacy writers and sync peers from freeze through verification and cutover. Rehearse with a backup and a dedicated empty destination. Retain the old SQL tables and objects throughout the process.

### Plan and protect storage

1. Run `plan` and review the complete inventory and diagnostics in a protected operator session. The default note path is `notes/<legacy-note-uuid>.md`, even for duplicate titles. Supporting paths come from the old relative path under the document's matching directory. Soft-deleted notes are retained outside the live bundle. Shared files needed by live documents may still be copied. Review the label and category catalog written to root `index.md`, exact label values, frontmatter conversions, and mapped references. Existing authored fields are preserved. Missing `type` on a legacy note is filled with `Note`. Malformed frontmatter, empty or invalid `type`, and missing bytes for a required attachment need explicit repair before migration.
2. If you need curated paths, supply `--paths` and an absolute path to a protected JSON file in both `plan` and `freeze`. The file maps legacy note UUIDs to exact bundle-relative Markdown paths, for example `{"00000000-0000-0000-0000-000000000001":"projects/manual.md"}`. Preserve the approved map with the run. Resolve path collisions and occupied targets before freezing. Preserve the catalog path `index.md` for migration.
3. Take and verify recoverable backups. Quiesce legacy API writers, workers, and sync peers, and drain in-flight operations and sync leases. On the legacy S3 store, keep the migrator's required read access to objects and manifests. Disable other credentials and routes that can mutate that namespace, including cleanup, expiry, replication, overwrites, deletes, or multipart completion. Protect the destination bucket and prefix from external writers and lifecycle automation, leaving the embedded migrator's internal access. Keep normal clients away from the staged bundle until validation is complete. Apply the IAM and network changes and check them with the ordinary writer credentials before passing the `--protected-storage` attestation.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["plan", "team"]))'
```

### Freeze, copy, verify, and cut over

Run `freeze` to set the legacy SQL fence and capture the authoritative checkpoint, frozen inventory, and target identity. An `active_sync_leases` error means leases still need to drain. A later failure in `freeze` can leave the fence in effect, so check `status` before retrying or reopening the service. Record the returned run ID. If the record was lost, read `GSMLG.GaoKnowledge.Migration.Journal.control().run_id` through release RPC.

```sh
./bin/gsmlg_umbrella rpc '
  result = GSMLG.GaoKnowledge.Operator.run(["freeze", "team", "--protected-storage"])
  IO.inspect(case result do {:ok, run} -> {:ok, run.id}; other -> other end)
'
```

In the following commands, replace `RUN_UUID` with the ID from `freeze`. Copy is resumable and uses create-only writes. On transient interruption, keep the storage controls in place and repeat `copy` with the same ID. Verification compares the frozen source and the current target identities, revisions, and SHA-256 digests. Investigate any item error or source or target mismatch before proceeding. Run a scan and compare the populated counts, representative downloads, mappings, and search results while ordinary writers are still fenced.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["copy", "RUN_UUID", "--protected-storage"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["verify", "RUN_UUID", "--protected-storage"]))'
```

After verification and the staging checks succeed, run cutover during the scheduled outage. `cutover` re-verifies before changing the durable mode.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["cutover", "RUN_UUID", "--protected-storage"]))'
```

After cutover reports success, check `status` for `:cutover` and the intended active bundle. Verify reads of migrated IDs return the current raw Markdown with frontmatter. Test an old attachment download through its verified file mapping, and test the existing note list and search queries. Legacy writes return `legacy_read_only` and migrated legacy PDF export is unavailable. Some legacy MCP reads are explicitly retired. Sync v1 returns `legacy_migration_in_progress` during the freeze and `legacy_sync_incompatible` after cutover. Retire the peers' v1 jobs for this corpus. The v1 schema, canonical hashes, and history remain available for retention. Use S3 for shared access to the migrated bundle. Enable the intended destination client access after these checks and keep the legacy source protected.

### Recovery and retention

- Before any copy attempt, `Operator.run(["abort-before-copy", "team"])` can reopen legacy access. Confirm legacy mode and storage consistency before restoring the old writers and peers. Once a copy intent exists, the abort refuses to reopen legacy writes.
- If the source checkpoint changes or a destination was modified, preserve the failed run and staged objects. Restore the storage protections, review the changed source, and replan to a freshly provisioned, configured, disjoint bundle while the corpus stays frozen. Use `Operator.run(["replan", "RUN_UUID", "replacement", "--protected-storage"])` through release RPC to reuse the existing path map. To supply a revised map, call `GSMLG.GaoKnowledge.Migration.replan("RUN_UUID", "replacement", protected_storage: true, paths: path_map)` with the reviewed map. Replanning abandons the old run, leaves staged objects in place, and returns a new run ID for copy, verify, and cutover.
- After successful cutover, a rollback requires an explicit restore or reconciliation. Quiesce every writer and take a fresh backup of the current PostgreSQL and ESS state before recovering. If any file-model writes occurred, inventory and reconcile them with the legacy model or preserve them for import into a forward recovery. Restore a verified, coordinated pre-cutover snapshot in isolation before reactivating old writers. A binary downgrade, TOML switch, or SQL schema rollback alone cannot preserve post-cutover edits and deletes.
- Record the cutover checkpoint, run ID, backup locations, owner, and earliest retention review date. Retain the original rows, storage objects and manifests, copied originals and identity mappings, audit and sync history, and both pre-cutover and post-cutover backups for the approved rollback and compatibility window. Keep mappings and target files for as long as legacy reads depend on them. Legacy data stays in place until a separately approved cleanup.
