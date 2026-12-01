# Gao Knowledge implementation report

## Source and delivery

- Starting umbrella revision `1627660e1d695790b2bf7038d1e50bf6a7b78139` on `main`. Delivery is the reviewable local change set based on that revision.
- The verified local `gsmlg_umbrella-5.13.12.tar.gz` has SHA-256 `27aee24c96521b42627231ce3a13883b220ab9c9fc6b16c4c288b9cec57f1de0`. Changed runtime source, migration, configuration and lock files matched the packaged source.
- Embedded ESS core and S3 listener use `0.9.1` at `e041054ad2c8be4d40d990d258e6449d353ba050`. `ess-source.lock` and `scripts/bootstrap_ess.sh` select the same source for development, GitHub Actions, and the Docker and Mix release workflows. The existing generic storage SDK remains `ex_storage_service_sdk 0.8.0`.
- Concord, ExTurso and Viewstamped Replication are locked at `3.2.0`. The umbrella uses one Concord application with the persistent ESS metadata backend. PTY session state continues to use `Concord.Local`.
- OKF conformance follows SPEC v0.3 at `527e81aff55992be21507e97004286789126f88c`. The parser uses the existing Formata and MDEx packages. YAML and Markdown projections retain diagnostic details and leave source bytes in ESS.
- No production migration, deployment, push, or release publication was performed.

## Architecture and state

`gsmlg_gao_knowledge` owns configured bundle paths, read and edit operations, repository projections, reconciliation, and migration. `gsmlg_storage` owns the version-coupled ESS adapter. The new admin MCP route `/mcp/gao_knowledge` uses existing administrative authentication and advertises `knowledge.read` and `knowledge.edit`. Network S3 clients use ESS IAM policy and the configured listener. `/gao_knowledge` provides the authenticated file browser and exposes local search without adding a file tool.

Three additive `GSMLG.Repo` migrations create file and link projections, recoverable edit intents and receipts, scan cursors, semantic index delivery state, migration runs and mappings, and a legacy writer fence. Rebuilding a bundle clears only the derived file, link, and index rows and restarts its scan. ESS holds file bytes, object metadata, and actual commit state. A revision binds the captured backend, bucket generation, exact key, head revision, and source version. PostgreSQL contains no new note-owned attachment relationship.

Full-prefix scans resume from durable progress, recheck absence only after complete listing, and restart on a new backend identity or bucket generation. A supervised worker advances bounded batches from PostgreSQL scan and delivery state. Existing Styx delivery remains available for legacy notes. Edits recover through their original ESS operation IDs. The guarantee is convergence to current committed state after successful scans and work. S3 changes may be temporarily ahead of both local and semantic indexes, and intermediate writes can be superseded between scans.

The legacy migration inventories SQL rows and exact S3 bytes, journals deterministic create-only operations, and verifies target generations, revisions, and digests before cutover. Existing Markdown frontmatter and exact labels are retained. Soft-deleted notes and old sync data remain in the legacy database and archive. Legacy read compatibility resolves verified mappings, and the SQL fence prevents writes from older application code after freeze. Sync v1 keeps its existing formats and is disabled for legacy cutover. The operator must also quiesce or restrict independent S3 clients during the offline copy window.

## Acceptance evidence

| Case | Evidence |
| --- | --- |
| A01 | OKF conformance fixtures cover minimal concepts, unknown types, and optional title. |
| A02 | OKF fixtures exercise ordinary Markdown, YAML errors and binary assets. |
| A03 | OKF and archive fixtures exercise reserved names, root metadata and excluded paths. |
| A04 | Link fixtures cover percent encoding, fragments, relative and root-relative resolution and bundle escape. |
| A05 | Text, OKF and archive fixtures plus the signed S3/PG round trip cover Unicode, CRLF, unknown metadata and byte-preserving edits. |
| A06 | ESS contract and integrated flow race two writers at the same revision. |
| A07 | ESS contract verifies identical-content ABA and fresh bucket generation after recreation. |
| A08 | Text fixtures verify missing, ambiguous and overlapping matches reject the complete edit before an intent is written. |
| A09 | Integrated flow loses PG completion after real ESS commit and repeats the same request ID. |
| A10 | Integrated flow rejects the same request ID with a different payload. |
| A11 | ESS contract covers immutable version reads and integrated flow returns `version_unavailable` for a replaced null version. |
| A12 | Signed S3 flow projects puts, copies, deletes and multipart completion into PostgreSQL and local search. |
| A13 | Integrated flow injects a database error after the real object commit and repairs the persisted intent on the next scan. |
| A14 | Integrated flow uses direct S3 writes and resumes a scan across process termination. |
| A15 | Integrated flow preserves existing projections through interrupted listing, then verifies bucket recreation and prefix reconfiguration. |
| A16 | Integrated delayed-provider fixture verifies stale delivery cannot replace the current index row and stale hits are rejected. The production provider is optional and was unconfigured locally. |
| A17 | Integrated flow removes an ordinary note while its supporting bytes and another document's reference remain. |
| A18 | Integrated flow preserves its edit receipt through a rebuild. The signed-S3 migration fixture also rebuilds its projections and resolves the original attachment mapping. |
| A19 | PostgreSQL migration fixtures and signed-S3 migration exercise duplicate titles, distinct identities, retained deletions, missing bytes, resumed copies and source/target fencing. |
| A20 | Migration round trip covers exact labels, bytes, legacy catalog metadata and existing frontmatter. |
| A21 | Integrated flow exports and reimports a quiesced bundle between real ESS buckets. |
| A22 | Migration and compatibility fixtures cover SQL fencing, mapped legacy reads and explicit v1 incompatibility. |
| A23 | The assembled umbrella release migrated and booted with the locked ESS core and listener, recovered the original S3 bytes after restart, and exercised `PTYSessionRecord` over `Concord.Local`. |
| A24 | Admin MCP route tests inspect authenticated `tools/list` and exercise actual ESS-backed `knowledge.read` and `knowledge.edit`. |
| A25 | Admin authentication and bundle boundary tests plus signed ESS IAM tests cover unauthenticated, readonly and write access. |

## Verification commands

The test runs use disposable PostgreSQL 16, Elixir 1.18.5 with OTP 28, and loopback ESS metadata, blob and staging roots. Native compilation uses the repository's Rust 1.99.0 toolchain. The production asset build uses Node 26.

- `bash scripts/bootstrap_ess.sh` and `mix deps.get --check-locked` passed in development, test and production. The source checkout and Hex lock agree. Hex reported advisories for the existing `db_connection` and MDEx pins.
- `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_knowledge_ess.exs` exercised five real ESS/Concord contracts, including signed multipart, scoped readonly IAM, strong commit conditions, and stable receipts.
- `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_knowledge_flow.exs` passed six tests for signed network writes, read/edit, operation receipts, scan failure and recovery, stale semantic delivery, and quiesced archive round trips. It uses a migrated disposable database named `gao_knowledge_*`.
- `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_knowledge_migration.exs` passed the real ESS, signed S3, and PostgreSQL migration and rebuild fixture.
- `mix test apps/gsmlg_gao_knowledge/test apps/gsmlg_config/test apps/gsmlg_storage/test apps/gsmlg_gao_note/test apps/gsmlg_web/test apps/gsmlg_admin_web/test` reported 39 Gao Knowledge, 134 configuration, 191 storage, 385 GaoNote, and 573 admin tests with zero failures in those apps. The repository's normal filters excluded 27 configuration and 8 admin tests in that run. Legacy S3 tests used a separate signed localhost ESS listener.
- `mix test apps/gsmlg_web/test` reported 203 tests and one unrelated homepage assertion failure under the unchanged `zh-Hans` test default. The unchanged test expects `Home`. The three homepage tests passed with `GSMLG_I18N__DEFAULT_LOCALE=en`, while the blog fixtures expect the ordinary `zh-Hans` default. The compatibility tests pass under the ordinary locale.
- `elixir --name gao_ui_check@127.0.0.1 -S mix test --include external apps/gsmlg_admin_web/test/gsmlg/admin_web/controllers/gao_knowledge_mcp_controller_test.exs apps/gsmlg_admin_web/test/gsmlg/admin_web/live/gao_knowledge_live_test.exs` passed six tests with Gao Knowledge enabled and loopback ESS configuration.
- `mix format --check-formatted`, `mix compile --warnings-as-errors` in development and test, and `mix credo --strict` passed. The development `mix dialyzer` gate exited 2 with 157 warnings and no skips. The test-environment run reported 197 warnings and 13 existing skips. The manually started ESS applications are included in the PLT, and neither run reported findings in the new knowledge or embedded ESS modules. The workflow treats Dialyzer as non-blocking.
- `npm test` passed 86 tests. Both web profiles built their production assets during release packaging. `actionlint` passed for the changed workflows, and `bash scripts/update_version.sh --check` confirmed the umbrella version is `5.13.12` throughout.
- `MIX_ENV=prod mix release gsmlg_umbrella` built the actual umbrella release from the delivered sources. The release schema migration passed against a disposable database. With the standard telemetry file location redirected to a writable scratch path through `RELEASE_SYS_CONFIG`, the assembled release started, reported `/health/ready`, accepted signed S3 traffic, and populated PostgreSQL search. Restarting on the same data root recovered exact bytes, processed a conditional edit, and verified `PTYSessionRecord` using `Concord.Local`.

The first release smoke attempt encountered the default telemetry log directory permissions and replaced the checkout's ignored `erl_crash.dump`. Subsequent smoke runs used a scratch working directory and crash-dump path.

## Optional provider and dependency boundaries

Local text search is populated transactionally with the file projection. When explicitly enabled, semantic delivery uses the configured GaoNote index and search URLs and version-specific external IDs. An `accepted` response remains pending. A `completed` response can advance only that current revision's state, and queries only present external hits matching current projected identities. The repository's provider contract does not define deletion or a completed-index status endpoint. Superseded external documents require provider-side retention or cleanup, and obsolete hits can consume the provider's result window. Provider cleanup and production semantic qualification need the actual provider contract before enabling this option.

The low-level ESS adapter could be replaced by a stable high-level API that atomically returns an immutable source and its current-head revision, reports a durable committed-operation result with original version and head revision, and pages a durable object-change feed across PUT, COPY, multipart completion, deletes, version changes and lifecycle events. The feed would need stable event IDs, replay, cursor expiry, retention, and consumer checkpoints. Reconciliation remains the baseline with the pinned source.

The legacy standalone `nix build` package derivations remain unqualified. Devenv, GitHub Actions, the Docker builders and the local Mix release workflow use the source bootstrap.

## Operator handoff

Use the runbook for staging configuration, IAM setup, backup, archive export and import, rebuild, migration and rollback. Capture the freeze run ID and retain the source SQL, object store, IAM encryption key, migration journals and sync history together throughout the rollback window. If users have started writing files after cutover, reconcile those changes before restoring the old service. [Operator runbook](operator-runbook.md)
