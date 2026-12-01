# Codex Goal: Deliver Gao Knowledge in gsmlg_umbrella

**Goal ID:** GAO-KNOWLEDGE-OKF-001  
**Date:** 2026-12-01  
**Working repository:** gsmlg-dev/gsmlg_umbrella  
**Design:** [design.md](design.md)  
**Suggested location:** docs/gao_knowledge/goal.md

This file is the implementation task brief to give to Codex in the repository. It is not a claim that an execution has already been created or started.

## Mission

Implement the approved Gao Knowledge design in this repository, including the working storage integration, OKF file model, two agent file tools, PG projections, reliable indexing, migration, and directory-oriented management UI.

Complete the work through real integration validation and a reviewable delivery. Do not stop after scaffolding, renaming modules, or producing another plan.

Read docs/gao_knowledge/design.md completely before changing code. Follow the current repository AGENTS.md and any applicable instructions below it. Recheck the actual branch and dependency versions rather than treating the design's source snapshots as the latest code forever.

## Non-negotiable requirements

1. Product name: Gao Knowledge. Target app/module: gsmlg_gao_knowledge / GSMLG.GaoKnowledge.
2. ESS/S3 files and keys are authoritative. PostgreSQL contains knowledge projections and separately durable runtime state.
3. Portable metadata remains in Markdown frontmatter, preserved with the source bytes.
4. All supporting files are ordinary files. A note foo.md conventionally uses foo/ for supporting material.
5. The convention does not create file ownership, attachment entities, exclusive note relationships, or cascading deletion.
6. The new knowledge file MCP endpoint exposes exactly **knowledge.read** and **knowledge.edit**.
7. Listing, creation, complete replacement, upload/download, copy/delete, and copy/delete moves use S3. Do not add duplicate knowledge CRUD tools.
8. Preserve the existing search capability through its current query/API boundary. This goal does not add a new knowledge.search file tool or invent a new vector engine.
9. Direct S3 changes and MCP edits both reach projections and indexes, including after a crash or lost notification.
10. Concurrency is enforced against actual ESS head state at commit. PG timestamps and content hashes are insufficient.
11. No silent data loss during migration or legacy synchronization.
12. Do not modify dependency source code, copy ESS's transaction engine into the host, or ship a test double as the production backend.

## Working rules

- Use the existing Nix/devenv, Elixir/OTP, Repo, configuration, telemetry, UI, and release conventions.
- Prefer pure parsing/editing functions and explicit effect boundaries.
- Inspect the working tree first and preserve unrelated changes.
- Use a focused branch/worktree if the environment supports it.
- Keep source-version-coupled ESS calls in one compatibility adapter with real contract tests.
- Develop against isolated test data, a test database, and a local ESS listener.
- Implement production migration commands and a runbook, but do not run a production cutover or delete production legacy data as part of this goal.
- Publishing, pushing, and deployment follow separate explicit instructions. Local implementation and verification should continue autonomously.
- If a dependency assumption fails, document the exact affected capability and evidence, continue unaffected work, and do not call the blocked capability complete.

## Phase 0 — Revalidate and prove the dependency contracts

### Tasks

- [ ] Read the design, root/nested AGENTS.md, relevant configuration, and existing GaoNote/storage/sync tests.
- [ ] Record current repository and ESS source revisions in the implementation report.
- [ ] Inventory code references to gsmlg_gao_note, GSMLG.GaoNote, gao_note tables, attachment deletion guards, sync pins, routes, and configuration.
- [ ] Verify the current SDK integration rather than relying on the stale ex_aws paragraph in AGENTS.md.
- [ ] Reproduce an embedded ESS core plus an actual S3 listener in an isolated host.
- [ ] Establish a committed ESS source lock and reproducible checkout/bootstrap for development, CI, and releases if using the documented sibling checkout.
- [ ] Resolve Concord dependencies and configure the persistent backend while keeping existing Concord.Local PTY behavior.
- [ ] Prove raw object IO, current-head revision selection, conditional write conflicts, and stable operation retry against real ESS.
- [ ] Use linearizable reads for all before/after bucket and head checks against one captured backend; keep host mutations at ObjectService's content boundary.
- [ ] Verify how the exact selected ESS version reports committed versions and unresolved operations.

### Dependency details to verify

The reviewed ESS 0.9.1 core is embeddable, but its S3 application is not included in the core Hex package. Do not assume an unpublished package exists. Use the documented source-checkout integration or a newer officially supported packaging route that you actually verify.

Path dependencies need an explicit source SHA/Nix lock beyond mix.lock. Prepare the same source revision in CI and release builds; no developer-specific absolute paths.

The reviewed low-level read interfaces include Metadata.Keys.object_head/2, Metadata.Backend.Concord.get/2 with record revisions, and Metadata.BucketLifecycle.generation/1 operating on a bucket record. The expected-revision mutation remains an ObjectService operation with metadata options.

Test bucket deletion/recreation and content A→B→A. Do not weaken the concurrency requirement to If-Match on an ETag if that permits an old edit token to become valid again.

### Exit evidence

A small real integration test proves the host can boot the selected core/listener and exercise the revision/operation contracts. Update design notes if a source assumption changed. A mock-only proof does not satisfy this phase.

## Phase 1 — Establish Gao Knowledge boundaries

- [ ] Introduce the new app/module and wire it through umbrella dependencies, supervision, release inclusion, configuration, routes, and telemetry.
- [ ] Keep generic storage integration in gsmlg_storage or an appropriate shared storage boundary.
- [ ] Define configured bundle-to-bucket/prefix mappings with captured backend identity.
- [ ] Add additive migrations under GSMLG.Repo for projections, operation intents/receipts, scan state, and migration mappings.
- [ ] Preserve legacy data and cross-application references until the cutover paths are implemented.
- [ ] Update TOML schema, setup, defaults, and runtime initialization ordering.
- [ ] Preserve existing readonly/write authorization boundaries without inventing a new user system.

**Exit:** the release can boot with the new domain wired in; no duplicate ESS/Concord instance or second canonical document store is created.

## Phase 2 — Implement the OKF file model

- [ ] Treat every stored object as a file; classify Markdown concepts, ordinary Markdown, reserved files, assets, and excluded control paths.
- [ ] Implement safe UTF-8/YAML parsing and store complete source-preserving diagnostics.
- [ ] Accept optional titles, empty bodies, unknown types, unknown nested extensions, and broken links as specified by OKF v0.3.
- [ ] Implement standard relative/root-relative URI resolution and concept/file link projections.
- [ ] Keep the foo.md / foo/ convention independent of title, ownership, and deletion.
- [ ] Preserve Markdown concepts that happen to reside inside another note's supporting directory.
- [ ] Implement byte-preserving import/export for a quiesced bundle, including conflict reporting and archive path safety.
- [ ] Define PG JSONB/text projection handling for values it cannot represent without changing the original object.

**Exit:** conformance and round-trip fixtures pass, including unknown metadata, reserved files, links, Unicode, line endings, and supporting-file reuse.

## Phase 3 — Implement only read and edit

### knowledge.read

- [ ] Return exact text with a strong source revision and actual range/truncation metadata.
- [ ] Support bounded line/range reading and revision-bound continuation.
- [ ] Keep consecutive reads pinned to a consistent version or return explicit version_unavailable.
- [ ] Never treat the replaceable S3 version ID "null" as a historical source identity.
- [ ] Make malformed OKF text readable so an agent can repair it.
- [ ] Route binary downloads through S3 with a structured unsupported-media response from this text tool.

### knowledge.edit

- [ ] Require expected_revision, stable request_id, and exact replacement edits.
- [ ] Validate all original match locations before producing one replacement object.
- [ ] Reject missing, ambiguous, and overlapping matches without partial writes.
- [ ] Preserve all unmodified bytes, including frontmatter formatting.
- [ ] Support the specified existing-empty-file case and no-op behavior.
- [ ] For a no-op, still check the expected current revision and persist its idempotent receipt without creating a new object version.
- [ ] Persist a recoverable intent before submitting the ESS operation.
- [ ] Freeze request-affecting timestamps/version IDs/metadata for identical retries.
- [ ] Commit through the actual ESS condition boundary.
- [ ] Return a committed operation/version receipt separately from the current head.
- [ ] Recover response-loss retries and reject reuse of a request ID for a different payload.
- [ ] Distinguish committed content from index visibility.

### Tool surface

- [ ] Assert tools/list on the new endpoint contains exactly knowledge.read and knowledge.edit.
- [ ] Do not add list/write/create/move/delete/search helpers under the new knowledge file namespace.

**Exit:** concurrency, response loss, original-byte preservation, and exact tool-registry tests pass against real storage, not only a fake adapter.

## Phase 4 — Make direct S3 writes converge reliably

- [ ] Implement durable full-prefix reconciliation with scan identity, page progress, observed object revisions, and bounded work.
- [ ] Atomically persist each observed state change with its projection/index work in PG.
- [ ] Reconcile existing files, overwritten files, ordinary assets, deletes, completed multipart writes, and copies.
- [ ] Require a complete scan before absence handling; recheck current state before deletion.
- [ ] Invalidate scan cursors and absence candidates when the backend identity or bucket generation changes.
- [ ] Recover pending MCP operation intents and resume scans after process restarts.
- [ ] Keep periodic from-start scans even when notifications are enabled.
- [ ] Add version/generation fencing to projection updates, links, deletion jobs, and index requests.
- [ ] Fence against the latest durable observed/desired revision and report temporary lag for S3 changes not yet observed.
- [ ] Preserve existing text search and configured external search integration.
- [ ] Verify external provider update/delete/version semantics. Never treat accepted as indexed.
- [ ] Use provider-side revision conditions or version-specific external identities with stale-hit rejection.
- [ ] Report last completed scan, desired/indexed revisions, backlog, and errors.

The reviewed ESS has no generic durable object-change feed. Deliver the design's reconciliation baseline now. PubSub/webhooks can accelerate work, but a dropped notification must not break correctness.

The required guarantee is convergence to current committed state, not a complete history of every intermediate write. Record this boundary explicitly in operator documentation.

**Exit:** network S3 writes appear in projections, missed notifications are repaired, stale work cannot replace accepted current state, and incomplete listings cannot remove the corpus.

## Phase 5 — Migrate legacy data and define cutover

- [ ] Implement dry-run inventory with stable target paths and conflict/missing-byte diagnostics.
- [ ] Before actual copying, quiesce legacy writers/sync, protect source objects and migration targets, and capture the authoritative frozen source checkpoint.
- [ ] Persist note, API, attachment, and storage-file identity mappings; do not assume IDs are equal.
- [ ] Move/copy supporting bytes into the selected conventional paths with create-only protection and digest checks.
- [ ] Preserve exact label values and catalog metadata in the documented extensions/archive.
- [ ] Preserve existing frontmatter; avoid duplicate envelopes or silent field replacement.
- [ ] Define the missing-type migration branch for existing valid frontmatter; explicitly report empty/invalid type decisions.
- [ ] Rewrite only mapped Markdown/embedded reference targets and verify them.
- [ ] Make item processing resumable and idempotent across crashes.
- [ ] Verify source checkpoint stability and migration-owned target revisions/digests on resume; require re-planning when the frozen source changes.
- [ ] Keep soft-deleted notes out of the searchable live bundle and preserve them in retained legacy data/archive.
- [ ] Keep object copying out of Ecto schema migrations; provide separate Mix/release functions.
- [ ] Implement the explicit legacy read-only/disabled mode after cutover.
- [ ] Retain legacy read/download identity redirects through the new file mappings where applicable.
- [ ] Quiesce and explicitly disable incompatible sync v1 for migrated bundles; do not alter its schema/hash under version 1.
- [ ] Retain original SQL rows, objects, mappings, and sync history for the documented rollback window.
- [ ] Document rollback limits once new file-based writes have occurred.

A missing known legacy attachment is an item failure, not an ordinary optional broken link. A title collision must not produce a random new path on each rerun.

**Exit:** a representative populated fixture migrates, reruns safely, preserves values and bytes, and cannot be corrupted by an old writer after cutover.

## Phase 6 — Finish the product surfaces

- [ ] Rename visible product labels to Gao Knowledge.
- [ ] Provide the bundle/directory/file management view using the existing UI stack.
- [ ] Reuse S3-backed storage operations for upload/copy/delete actions.
- [ ] Use the same conditional edit domain operation from the UI.
- [ ] Show supporting-directory files separately from actual references.
- [ ] Surface parse/link diagnostics, current projection/index state, and migration/sync status.
- [ ] Update old route redirects and compatible download endpoints without retaining attachment ownership.
- [ ] Add operator instructions for configuration, dependency bootstrap, backup, rebuild, migration, and cutover.
- [ ] Keep portable OKF data independent of private application control objects.

**Exit:** the existing application presents the new model coherently; it is not merely a backend feature hidden behind the old attachment UI.

## Phase 7 — Verification and handoff

Run the current repository's required formatting, compilation, linting, affected tests, and CI-equivalent checks. At the reviewed baseline these include:

- mix format --check-formatted
- mix compile --warnings-as-errors
- mix credo --strict
- Affected Gao Knowledge, storage, configuration, web/admin, and sync test suites
- The existing JavaScript test/build workflow if those assets changed
- The repository's Dialyzer gate at its documented severity
- An OTP release build and isolated startup with the locked ESS source layout

Do not hide a failure by disabling tests or suppressing warnings. Distinguish pre-existing unrelated failures from regressions with evidence.

### Required real integration demonstrations

- [ ] A real S3 client reaches the ESS listener and executes List, Head, Get, Put, Copy, Delete, and multipart completion.
- [ ] Two independent clients cannot both commit an edit from the same revision.
- [ ] Identical-content ABA and bucket/object recreation invalidate old tokens.
- [ ] A committed edit with a deliberately lost response is recovered by the same request ID.
- [ ] S3 writes bypassing the MCP layer are observed and indexed.
- [ ] A process failure between ESS commit and PG completion is repaired.
- [ ] A failed/partial scan does not infer deletions.
- [ ] Delayed external index work cannot publish an accepted stale result.
- [ ] A note can be removed while its shared supporting files remain.
- [ ] Derived PG data can be rebuilt while durable operations and mappings remain intact.
- [ ] A quiesced OKF export/reimport preserves paths, bytes, and metadata.
- [ ] The release starts once with the intended ESS/Concord configuration and existing PTY local state behavior.

Mount-client compatibility is optional additional evidence. Do not let a FUSE integration replace or block the direct S3 and MCP acceptance tests.

## Definition of done

This goal is complete only when:

1. The design's acceptance cases A01–A25 are mapped to passing evidence or a clearly identified out-of-scope optional provider check.
2. The new live domain has no note-owned attachment entity or cascade.
3. Exactly two new knowledge file tools are exposed.
4. Conditional edit and recovery behavior are proven with the actual ESS dependency.
5. Direct S3 updates converge through durable reconciliation.
6. Migration, rebuild, compatibility cutoff, and rollback procedures are implemented and documented.
7. Runtime configuration, admin surfaces, and release packaging use Gao Knowledge consistently.
8. Source changes, dependency lock/bootstrap, migrations, tests, and docs form a reviewable implementation.
9. The final report states what was implemented, exact test commands/results, remaining material limitations, and operator actions.

A skipped mandatory real integration check is a remaining blocker, not a passing gate. An external optional semantic provider being unconfigured should be reported as such without inventing test evidence.

## Required implementation report

Create docs/gao_knowledge/implementation-report.md containing:

- Starting and delivered revisions.
- Dependency source identities and any changes from the design baseline.
- Architecture/schema/config changes.
- Compatibility and migration behavior.
- Acceptance matrix with test references and results.
- Release/bootstrap verification.
- Known limitations and specific unverified assumptions.
- Exact operator steps for staging validation and a later production cutover.

If an upstream improvement would remove the low-level ESS compatibility adapter, document the requested high-level snapshot/operation-result/change-feed contract. Do not create or publish an upstream change automatically from this repository.

## Completion behavior

Continue until the definition of done is satisfied or a concrete environmental/dependency blocker prevents further progress. Resolve ordinary implementation choices from the design and repository context. Do not ask for confirmation on reversible local work already included in this goal.

When blocked, preserve the completed work, report the exact failure and evidence, and complete all independent tasks that remain possible. Never substitute another planning document for an implementation that the environment can support.

