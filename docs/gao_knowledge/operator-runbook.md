# Gao Knowledge operator runbook

Gao Knowledge serves Open Knowledge Format (OKF) bundles from embedded ExStorageService (ESS). S3 keys and object bytes, including Markdown frontmatter, are authoritative. PostgreSQL stores searchable projections and durable state for operations, scans, and external indexing. Each bundle maps to one bucket and an exact key prefix.

For offline replicas, see the [sync v1 client contract](sync.md) for scoped
credentials, signed S3 transfers, cursors, conditional writes and recovery.

## Local development library

Run `devenv up` from the repository root. The `dev-server` process runs SQL migrations, prepares a persistent development ESS key and root under `.devenv/state/gao-knowledge/`, starts the local ESS listener, and creates the configured dedicated bucket with an active namespace policy. The default development bundle is `library`, backed by `gao-knowledge-library` with an empty prefix. The signed S3 endpoint is `http://127.0.0.1:9030`.

The `node-name` file alongside the development store records the Erlang identity that owns its metadata. Keep this file with the store when restoring it. The startup script names a fresh node before starting ESS. A store created on `nonode@nohost` runs in standalone mode, with distributed-node controls unavailable while that store is mounted. If an older store has no marker, identify its original node before recording the name. Starting with a different name can prevent Concord from replaying the store.

For a local transfer that reads from an external S3 bucket, set `env.GSMLG_DEV_STORAGE_CLEANUP_ENABLED = "false";` in the checkout's ignored `devenv.local.nix`. This development setting keeps the shared storage cleanup worker stopped across restarts. The current transfer preview uses this setting.

Open `http://localhost:4111/gao_knowledge` and sign in to the admin app. A populated library opens its `index.md`; use the file browser to navigate directories.

- Browse the files and folders immediately inside each directory. Use **Per page** for 10, 25, 50, 100 or 200 entries. The browser starts at 50 and shows page controls when the directory spans multiple pages.
- Use **New document** to enter a filename, YAML frontmatter and a Markdown body. A new concept defaults to `type: Note` and a title derived from the filename. A missing terminal `.md` is added. The root index accepts bundle metadata. Nested indexes and log files follow OKF's reserved-file rules.
- Use **Edit document** to edit the YAML and Markdown in the same revision-checked save. The Markdown editor includes a preview. Existing ordinary Markdown can keep its empty frontmatter field. Truncated previews and mixed line endings use the exact-replacement editor. A concurrent change produces a revision conflict and requires a fresh read.
- Use **Search documents** to query the current PostgreSQL projection. Repeat the search after reconciliation to see newly created or edited content.
- Use **Upload a file** for Markdown, binaries and other ordinary files. Its path is relative to the current directory. Uploads and new documents use create-only writes. Use **Download** in the document header to retrieve an existing file.

A document becomes an OKF concept when its frontmatter has a valid `type`. Reserved `index.md` and `log.md` files retain their reserved roles. The supporting directory follows the filename stem, such as `index/image.png` beside `index.md` and `docs/design.v2/schema.json` beside `docs/design.v2.md`. Files in these directories can be shared through ordinary links. Deleting the Markdown leaves the supporting files in place.

## GaoNote retirement and upgrade

The retirement release removes the GaoNote application, REST/MCP compatibility endpoints, admin pages, sync v1, and offline GaoNote import commands. Required SQL migration `20261203000000` removes empty retired tables automatically. When product/import records or identified legacy storage/jobs remain populated, it preserves every source table and row, emits an operator instruction, and records the required migration as applied. Knowledge can then start normally while operators inspect the transfer and retain its originals.

After verifying the completed Knowledge transfer, source archive, original-byte hashes and attachment payloads, the operator can explicitly select manual migration `20261203000100` from `gsmlg/priv/repo/manual_migrations`. It shares the same table and row selection logic with the required migration and requires `GSMLG_RETIRE_GAO_NOTE_DATA=1`. A transfer with a blocked or unavailable object retains its source until that object is resolved and verified.

From a source checkout, invoke the manual migration once.

```sh
GSMLG_RETIRE_GAO_NOTE_DATA=1 mix ecto.migrate -r GSMLG.Repo \
  --migrations-path apps/gsmlg/priv/repo/manual_migrations --to 20261203000100
```

An assembled release can select the same path without starting the application.

```sh
GSMLG_RETIRE_GAO_NOTE_DATA=1 ./bin/gsmlg_umbrella eval '
  Application.load(:gsmlg)
  path = Application.app_dir(:gsmlg, "priv/repo/manual_migrations")
  {:ok, _, _} = Ecto.Migrator.with_repo(GSMLG.Repo, fn repo ->
    Ecto.Migrator.run(repo, path, :up, to: 20261203000100)
  end)
'
```

Keep the flag scoped to the verified retirement invocation. The normal service environment preserves populated sources. Before the required migration has been applied, the same explicit flag also permits it to retire populated data. A later purge uses the separately selected manual path because the required migration has already been recorded.

Both purge paths delete the product tables, MCP credentials, sync state and old import journal, along with the retired index/purge workers' jobs and identified GaoNote rows in the shared legacy storage catalog. Shared users, other storage records and the current Knowledge tables survive. Source-table locks keep checking and deletion in one transaction. The `down` operation raises because deleted records cannot be reconstructed.

Before applying the upgrade to an existing corpus, inventory the distinct storage file IDs referenced by attachment rows, sync pins, purge-worker arguments and the legacy SQL catalog. Match them to S3 manifests and record their exact `s3_key` values and variants. Preserve that inventory before the SQL migration deletes those lookup sources. Operators own cleanup of remote, shared and versioned objects, old manifests and any external index records. The local development retirement covers its local database and development data. The database migration has no S3 deletion side effects.

Historical goals and validation reports describe earlier releases. Current backup and restore procedures apply to Knowledge's ESS state and PostgreSQL projections/operational records.

## Bootstrap and start

From the repository root, in the supported Elixir/OTP and Node environment, prepare the pinned ESS core and S3 listener before resolving Mix dependencies. Devenv, CI, and the Docker builders call the same bootstrap script. The script reads `ess-source.lock`, validates the repository and commit, and requires a clean `.ess-source` checkout. An OTP release already contains the built applications.

```sh
bash scripts/bootstrap_ess.sh
mix deps.get
mix npm.ci
MIX_ENV=prod mix release gsmlg_umbrella
```

Add the following to the site's full TOML file selected by `GSMLG_CONFIG_PATH`. `enabled` defaults to `false`. The general `[storage]` configuration remains independent of this embedded Knowledge store.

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

Review the retirement boundary above and run the release's SQL migrations before starting the upgraded application. The migration command opens the Repo and performs schema work without starting the ESS host or copying objects. Start the release with the service manager and confirm the listener answers `/health/ready`, then provision and test the bucket before handing it to clients.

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
# Starts and removes its own private PostgreSQL cluster.
mix run --no-start scripts/test/gao_knowledge_migration.exs
```

On the assembled staging release, create the bucket and exercise signed List, Head, Get, Put, Copy, Delete, and multipart completion. Use `index.md` and `index/image.png` with a link from a different document. The supporting directory removes only the last `.md` and applies to reserved index and log files at every depth. Confirm the admin page at `/gao_knowledge` shows the supporting directory and projected links after a completed scan. Delete the Markdown file and confirm its supporting file and the other reference remain usable. Restart with the same node name and data root, then confirm signed credentials, policy status, bucket contents, and Concord.Local-backed PTY behavior.

Initialize an authenticated MCP session at the admin endpoint `/mcp/gao_knowledge`. It uses an admin Guardian bearer access token. Verify that `tools/list` returns exactly `knowledge.read` and `knowledge.edit`, that unauthenticated requests are rejected, and that an unknown bundle cannot be accessed. Read a file and edit it from two independent sessions using the same initial revision. Expect one commit and one conflict. Replaying the winner's exact request with the same request ID must recover its receipt. Exercise document creation, full editing, exact replacement, search and ordinary file uploads through the authenticated admin page.

## Routine operations and limits

Run operator calls through RPC against the running release. `eval` and a separate Mix process can start or contend with infrastructure from the live release. The local equivalent is `mix gao_knowledge <arguments>` in a standalone development instance with its own database, listener, and data root. Check the returned `{:ok, ...}` or `{:error, ...}` before advancing. `IO.inspect/1` prints the return value and can exit successfully even for an application error.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["status"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["status", "team"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["scan", "team"]))'
```

`status` without a bundle returns a map of configured bundle IDs to their reconciliation status. Bundle status shows the scan phase, `last_completed_at`, scan error, pending operations or refreshes, and semantic backlog. `scan` forces one bounded advance and reports `:more` while work remains. The background worker resumes from durable progress and starts periodic fresh passes. Check for a new `last_completed_at` and resolve scan errors before assessing freshness. Missing objects are confirmed against the current store only after a full listing. Direct S3 writes converge to the latest committed state after scans and work finish. Scans record the observed current state and may miss intermediate writes. If an edit returns `operation_pending`, retry with the same actor, bundle, path, expected revision, edits, and request ID. On a conflict, re-read before preparing a new edit.

| Surface | Current limit or behavior |
|---|---|
| `knowledge.read` | Existing UTF-8 text without NUL. At most 16 MiB per source file. Defaults to 200 lines and 64 KiB per reply, with ceilings of 10,000 lines and 256 KiB. Use the returned cursor on its own with the original bundle and path. |
| `knowledge.edit` | At most 100 exact replacements and 256 KiB combined `old_text` and `new_text`. Both source and result are limited to 4 MiB. Use S3 for creation, full replacement, binaries, or larger files. |
| Text projection | Markdown over 4 MiB gets a `projection_limit` diagnostic and remains available through S3. Malformed frontmatter remains stored and can be repaired as text. |
| Admin file operations | Upload and download are bounded to 32 MiB. Uploads create new paths. Use an authorized S3 client for copies and single-file deletions. Moving a file changes its path identity and can leave links needing repair. |
| Portable ZIP | One-volume ZIP with UTF-8 paths, stored or deflated data, a limit of 20,000 entries, and separate 128 MiB archive and expanded-byte limits. Dot-prefixed paths are excluded. Unsafe paths, incompatible names, duplicate or case-folded path collisions, and symlinks are rejected. |

Local text search uses the projections and remains available with `semantic_index = false`. To use the optional semantic provider, set `semantic_index = true` under `[gao_knowledge]` and supply `index_url` and `search_url` in the same section. Configure `search_token` when required and protect it as a secret. Index requests use a revision-specific document ID. An accepted delivery is retried and only a completed delivery is marked ready. Search filters hits against the current projected revision, so stale provider records cannot appear as current results. The documented provider API has no delete operation. Old provider records may remain and need provider-side retention management. Provider behavior in production is unqualified.

## Back up, restore, and rebuild

Take a coordinated backup with writers and background jobs quiesced. Preserve the full ESS data root, the PostgreSQL database, the deployment configuration and secret references, the original `ESS_MASTER_KEY`, and the release/node identity. Keep durable operation intents and receipts, scan cursors and external index delivery state in the database backup. Restore the matching ESS and database snapshots into an isolated instance using the same node identity as planned for recovery. Before restoring service, compare sample key inventories and byte digests and check IAM and an existing operation receipt.

A portable archive is useful for transferring current visible OKF paths and bytes. For an export, pause writes through S3, MCP, and admin for the entire bundle. Before importing, protect the destination from other writers and provision its bucket. Use a new path for each export in a protected directory on the release host. ZIP imports preserve paths and content bytes, infer the content type from the filename, and report `written`, `conflicts`, and `rejected`. An `{:ok, ...}` report can contain conflicts and partial success. Compare source and destination paths and digests before accepting the transfer. The archive excludes S3 version history and metadata, dot paths, and durable database state. Retain a full backup for recovery.

```sh
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["export", "team", "/var/backups/gao-knowledge/team.zip"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["import", "restore-test", "/var/backups/gao-knowledge/team.zip"]))'
./bin/gsmlg_umbrella rpc 'IO.inspect(GSMLG.GaoKnowledge.Operator.run(["rebuild", "team"]))'
```

`rebuild` clears a bundle's file, link, and index projections and resets scan progress while preserving object bytes and operation intents and receipts. Search and diagnostics may be incomplete until a new scan finishes. Monitor the bundle status, then compare representative S3 objects, projected links, and search hits. Leave the durable tables in place.
