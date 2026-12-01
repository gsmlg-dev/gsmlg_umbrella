# Gao Knowledge: OKF Files on Embedded ESS

**Status:** Ready for implementation  
**Date:** 2026-12-01  
**Target repository:** gsmlg-dev/gsmlg_umbrella  
**Suggested repository location:** docs/gao_knowledge/design.md  
**Execution brief:** [goal.md](goal.md)  
**Product name:** Gao Knowledge / gao-knowledge  
**OTP application:** gsmlg_gao_knowledge  
**Elixir namespace:** GSMLG.GaoKnowledge

## 1. Outcome and accepted decisions

Replace GaoNote's note-and-attachment storage model with an OKF-compatible knowledge filesystem exposed through S3. Markdown, frontmatter, ordinary files, and object paths are authoritative. PostgreSQL supplies query projections and durable application state.

The accepted scope is:

1. Use ExStorageService (ESS) as the preferred embedded object store, with an S3 listener for other agents on the network.
2. Expose exactly two new knowledge file MCP tools: **knowledge.read** and **knowledge.edit**.
3. Use S3 for listing, object creation, complete replacement, upload/download, copying, and deletion. A move is an explicit copy/delete operation.
4. Store all supporting files as ordinary files. For projects/architecture.md, the conventional supporting directory is projects/architecture/.
5. Keep portable knowledge metadata in the Markdown frontmatter. Store parsed metadata, directory and link projections, and index state in PostgreSQL.
6. Retain the existing search capability as a separate query service/API. Do not introduce another new knowledge search or CRUD tool in this file-tool surface.
7. Migrate existing notes, labels, files, and identities through a resumable, verified process. A product rename alone does not satisfy this design.

This document describes an implementation target, not an already implemented feature or a deployment report.

### Out of scope

- A new general-purpose filesystem or distributed locking protocol.
- Reimplementing S3 in Gao Knowledge.
- A new embedding engine or mandatory replacement of the existing external search service.
- Automatic execution of OKF executor or attester code.
- A new full-bundle peer synchronization protocol.
- Automatic production migration, removal of production legacy data, deployment, or upstream publication.
- Adding knowledge.list, knowledge.write, knowledge.create, knowledge.move, knowledge.delete, or knowledge.search to the new MCP endpoint.

## 2. Source baseline and existing integration points

Recheck these versions when implementation starts. If the repository has advanced, preserve the accepted requirements and update the dependency notes with actual evidence.

| Component | Reviewed baseline | Consequence |
|---|---|---|
| gsmlg_umbrella | main at 1627660e1d695790b2bf7038d1e50bf6a7b78139 | Implement in the existing umbrella, Repo, configuration, and UI conventions. |
| ExStorageService | main at e041054ad2c8be4d40d990d258e6449d353ba050, version 0.9.1 | Embedding and object operations exist; a generic durable change subscription does not. |
| Open Knowledge Format | SPEC v0.3 at 527e81aff55992be21507e97004286789126f88c | This is the conformance baseline, including ordinary non-concept Markdown. |

Important observations from the source review:

- Current native GaoNote MCP tools are note-ID-based. They do not supply the proposed path-based read/edit contract. Existing authentication, MCP component infrastructure, and readonly/admin separation can be reused. [U1]
- Existing Agent Note compatibility helpers already implement strict content hunks and line inspection. Reuse suitable algorithms and regression fixtures without inheriting legacy ID, hash, or line-number semantics accidentally. [U2]
- Current storage uses ExStorageServiceSdk. Some prose in the root AGENTS.md still describes a superseded ex_aws bridge; implementation evidence must come from the current source. [U3]
- Storage bytes and managed manifests are already S3-backed. GaoNote relationships, sync pins, and leases remain in PostgreSQL. Do not restore a generic SQL storage catalog while adding knowledge projections. [U4]
- GaoNote has separate external search/index integrations and Styx delivery. An indexing acknowledgement of accepted does not prove search visibility. [U5]
- Existing sync v1 validates a closed snapshot and hashes its exact fields. It cannot silently become an OKF filesystem sync protocol. [U6]
- Runtime configuration uses the TOML schema/setup/defaults pipeline. SQL migrations belong to GSMLG.Repo, and the repository has an established release migration flow. [U7]
- ESS core owns storage metadata in Concord/VSR and stores bytes by content hash. Its physical disk layout is not the visible OKF directory layout. [E1]

## 3. Ownership and system boundaries

| Layer | Owns | Must not become |
|---|---|---|
| ESS | Object bytes, bucket/key identity, versions, conditional commits, storage metadata, S3 protocol behavior | A knowledge parser or embedding service |
| gsmlg_storage | Host storage integration, configured ESS context, generic object access, existing storage browser integration | A second knowledge-specific object store |
| GSMLG.GaoKnowledge | Bundle boundaries, text operations, OKF parsing, link resolution, diagnostics, projections, migration | An independent copy of the ESS transaction engine |
| PostgreSQL / GSMLG.Repo | Derived knowledge projections and durable application operations | A separately writable canonical document store |
| Styx | Recoverable asynchronous projection and indexing work | Evidence that an unrecorded S3 write was observed |
| Existing search service | Its configured retrieval/index capabilities | The authority for raw files |

Use pure functions for parsing, resolving references, classifying files, and applying edits. Keep storage, database, and task effects at explicit boundaries.

### One authoritative representation

The authority for a knowledge file is its exact object bytes at its exact key. The authority for portable metadata is the same file's frontmatter. Paths come from S3 keys.

A PostgreSQL title, body, tag, or link row is a projection. Updating a title through the UI changes the frontmatter through the same version-checked document operation, then updates the projection. It does not independently mutate a PG title column and hope a later export reconciles it.

ESS storage metadata remains in Concord. Do not move ESS's bucket/key/blob mapping into the knowledge database.

### Runtime state is not a disposable projection

Operation intents, idempotency receipts, scan checkpoints, migration mappings, compatibility identities, and retained sync state require durable storage. A projection rebuild must never truncate them.

## 4. Files, paths, and the supporting-directory convention

A bundle is an explicit configured boundary within a bucket. Bundle IDs map to an exact bucket and prefix; a tool caller cannot choose an arbitrary backend or escape that prefix.

Bundle prefixes within a bucket must be disjoint. With `namespace_policy = "dedicated-bucket"`, each configured bucket uses the ESS filesystem policy. Dedicate those buckets to knowledge data. Each bundle keeps its exact configured prefix, including when multiple disjoint bundles share a bucket.

| Bundle-relative path | Meaning |
|---|---|
| index.md | Optional root directory listing and bundle metadata |
| projects/architecture.md | Knowledge document |
| projects/architecture/diagram.svg | Supporting image |
| projects/architecture/example.json | Supporting data |
| projects/architecture/references/paper.pdf | Nested supporting material |
| projects/architecture/background.md | A Markdown file, potentially a concept in its own right |
| shared/logo.svg | Shared ordinary file |

Remove only the terminal `.md` from a visible valid Markdown path to choose the conventional supporting directory in the same parent. This gives `index/` for `index.md`, `docs/log/` for `docs/log.md`, and `docs/design.v2/` for `docs/design.v2.md`. Classification of index and log files stays reserved. Use the raw key for the stem and the frontmatter title for display. Extensionless assets have no inferred directory.

A document references its supporting file with a relative URI such as ./architecture/diagram.svg. All files remain addressable through their ordinary S3 keys.

### No attachment ownership

- Do not create a new attachment entity, note_id owner column, or exclusive relationship between a file and a note.
- A file may be unreferenced, referenced by several documents, or reused outside its conventional supporting directory.
- Deleting architecture.md does not delete architecture/ or its contents.
- Do not garbage-collect files because a note stopped referring to them.
- A UI's supporting-files panel is a directory listing. A referenced-files panel comes from the link projection. They answer different questions.
- A Markdown file inside a supporting directory follows the normal OKF classification rules. The directory does not force its contents to be assets.
- Existing gsmlg_storage manifests and cleanup rules for other applications are not removed as a side effect of this refactor.

### Exact keys and URI resolution are different operations

Tool paths are canonical bundle-relative object paths. Preserve case, Unicode, and literal key bytes representable by the interface. Do not silently trim, lowercase, collapse repeated separators, or rename objects.

Reject ambiguous tool paths, absolute host paths, NULs, and dot-segment traversal. The filesystem policy rejects incompatible portable names and case-folded or Unicode-normalized aliases at publication while retaining the original spelling of valid keys. Directory markers ending in `/` are rejected, including markers that contain bytes. Existing invalid keys and collisions require operator resolution before activation.

Markdown links are URI references. Decode and resolve them through a dedicated resolver, with tests for percent encoding, fragments, root-relative links, and allowed parent traversal inside the bundle. Do not reuse the old attachment path normalizer, which rejects all parent traversal. Never resolve a link against the application's working directory or host filesystem.

A copy/delete move is not a multi-object transaction. Moving a document changes its path-based OKF identity. The system diagnoses affected references and supports an explicit repair workflow; it must not claim a raw S3 move atomically rewrote every inbound link.

### ESS filesystem namespaces

ESS validates visible heads at the shared metadata commit boundary. A file can occupy `a` or a subtree can contain `a/b`. Compatible keys include `a.md` and `a/image.png` and, in a separate subtree, `a` and `ab/c`. Configured bundle-prefix components are reserved directories, even in an empty bucket.

The ESS checks use the same bucket revision as the object-head transaction. Races invalidate the losing check through the revision compare and require recomputing it. PUT, destination COPY, multipart completion and version deletion that would expose a historical head follow this path. Invisible versions do not occupy the namespace.

Policy metadata persists by bucket name in Concord and survives restarts and bucket generation changes. An explicit configuration opt-in places each named bucket under policy before the listener starts. Activation on populated storage fences new visible heads until validation succeeds. Operators can inspect and remediate existing conflicts while publication is fenced. Buckets outside the configured policy retain ordinary S3 flat-key behavior.

## 5. OKF v0.3 producer and consumer behavior

Implement a documented conformance fixture suite against the pinned specification. The format does not prescribe the storage backend. [O1]

### Classification and preservation

- Non-reserved .md files with a non-empty string type in frontmatter are concepts.
- A minimal concept may omit title and description and have an empty body.
- Markdown without frontmatter or type remains an ordinary readable file.
- Accept unknown concept types and preserve unknown fields at every nesting level.
- index.md and log.md are reserved at every depth and never become concepts.
- Non-Markdown files are ordinary assets, whether referenced or not.
- Dot-prefixed files/directories are outside the OKF bundle. Keep application control objects outside the visible bundle and define explicit backup handling.
- Parsing failure does not destroy, rewrite, or hide the underlying S3 object from ordinary storage access.

Use UTF-8 and YAML 1.2 core-schema parsing with a mapping at the top level. Detect duplicate keys and report them rather than silently discarding values. Apply parser resource limits without making larger original objects disappear. Use the existing format library where it satisfies these requirements; verify its actual YAML behavior with fixtures.

Keep raw bytes authoritative. Normalized JSONB is a query representation, not a lossless YAML serialization format. Values that cannot be projected faithfully receive diagnostics while the original remains available.

### Optional metadata semantics

Handle the specification's single-item list forms, absent/null/empty values, standard path fields, lifecycle state, provenance, and verification metadata. Preserve malformed or unknown values in the source and expose useful diagnostics.

Trust tiers use current verification events according to the specification. Unknown status values are not automatically stable; malformed stale_after values are not fresh. Do not invent generated timestamps, verification events, review dates, or successful attestation results. An arbitrary text edit must not automatically classify itself as meaningful generation or human verification.

The first release consumes and displays attestation-related metadata but does not execute referenced programs or claim an attestation was performed.

### Links, indexes, and logs

Resolve both document-relative and bundle-root-relative references. A reference that escapes the bundle is external. Resolution uses the observed inventory for the current bundle, backend and bucket generation. With `docs/a.md` present, `docs`, `docs/` and `/docs` identify the same directory when used from a root file. Missing targets remain unresolved until absence is supported by a complete pass. An observed target can enter or leave resolution without a source edit.

Build concept graph edges from standard Markdown links/reference links and the specification's path fields that resolve to concepts. Track image/asset references separately as file links. A source scope description remains a descriptor. For `sources[].resource` and root `license`, explicit URI/path syntax creates a reference and a bare value resolves as a reference only if present in observed inventory. This allows an extensionless `LICENSE` and preserves standalone SPDX identifiers and expressions as metadata. A dot alone has no path significance. Link lookups remain case-sensitive.

Root index.md may contain bundle frontmatter; a nested index.md does not. log.md has its specified optional history format. Do not regenerate these files during ordinary indexing. If the product generates an index, preserve existing root metadata and avoid overwriting user-authored content silently.

### Import and export

S3 objects already represent the bundle's files. An export writes the same relative paths and exact file bytes into a directory/archive, excluding application control objects. Import preserves paths and bytes and records conflicts instead of overwriting an existing target silently.

Archive extraction must remain inside the chosen output root and must not follow escaping symlinks. Case-colliding or filesystem-incompatible keys produce explicit diagnostics.

A quiesced export is the initial supported consistency mode. Do not claim an atomic live multi-object snapshot from a normal S3 listing. A future live snapshot may pin an inventory of immutable object versions before streaming them.

## 6. ESS embedding and reproducible dependency integration

### Host integration

Use one configured ESS instance and one shared Concord application per BEAM. Pass a validated ESS Context to internal ObjectService operations. Configure persistent metadata/blob/staging roots and the supported worker layout; do not let a host restart accidentally create a second metadata store. [E1] [E2]

The reviewed umbrella locks Concord 3.1.18, while ESS 0.9.1 requires the 3.2 line. Align the dependency family and runtime configuration. Existing PTY state uses Concord.Local; retain that local store while configuring the persistent ESS backend. Validate actual startup and shutdown rather than inferring compatibility from dependency resolution alone. [U8] [E3]

Integrate configuration through TOML schema, setup, defaults, runtime initialization, and release packaging. ESS and Concord configuration must exist before their applications start; late setup after dependency application startup is insufficient.

Expose the S3 listener to the configured network and retain existing authentication policy. A readonly MCP principal must not gain write access through a different entry point. Bundle metadata is not an authorization policy.

### Core and listener packaging

At the reviewed baseline, the Hex core package does not include the S3 listener. The ESS README documents using the core and S3 applications from a sibling source checkout. [E2] [E4]

Provide a reproducible dependency bootstrap:

1. Record the exact ESS commit in a committed version manifest or the repository's Nix dependency lock.
2. Prepare a separate checkout at a deterministic repository-relative location for development, CI, and release builds.
3. Use core and listener from the same checkout and unify the transitive core dependency in the host.
4. Verify checkout identity and cleanliness before building.
5. Prove clean-environment deps.get, compilation, and release startup.

A path dependency alone does not lock its source commit in mix.lock. Do not hard-code an operator's temporary absolute path, assume a listener Hex package exists, or edit the dependency checkout to make the host build.

If ESS gains a supported published listener package before implementation, prefer that verified release and update the dependency manifest and contract tests.

### Minimal storage integration boundary

Provide the following internal capabilities, using existing gsmlg_storage ownership where practical:

- Capture a stable backend/bundle identity for an operation.
- Obtain a consistent immutable read selection and strong current-head revision.
- Conditionally replace an existing object while preserving intended object metadata.
- Resolve a previously submitted operation or report an unresolved outcome.
- Page through exact keys and inspect current object state.
- Copy/delete through existing object operations.

This boundary is internal infrastructure, not additional MCP tools.

## 7. Strong revision contract

The concurrency token binds the backend, bucket generation, exact key, and the actual current-head revision. Include an immutable version identifier where available.

The S3 version identifier "null" is replaceable when versioning is disabled or suspended; it is not an immutable historical identity. A continuation must also bind the real revision and verifiable source identity. If the original source cannot be recovered, return version_unavailable.

Do not substitute a PG updated_at, legacy note revision, FNV line tag, content digest, or ETag for a strong object-head token. Identical content can be written again after another change; deletion and recreation must also invalidate an old token.

### ESS 0.9.1 compatibility adapter

The reviewed ObjectService APIs do not directly return the head modification revision. Current exported lower-level interfaces make a narrowly scoped compatibility adapter possible. [E5] [E6] [E7]

Keep all version-coupled reads in one module, with the ESS source locked and real dependency contract tests. All bucket/head reads below, including the repeated reads, use linearizable consistency against the same captured backend:

1. Read the bucket record with linearizable consistency and derive its generation.
2. Read the object's head through Metadata.Keys.object_head/2 and Metadata.Backend.Concord.get/2.
3. Obtain the selected object's immutable source through ObjectService with that bucket generation fixed.
4. Re-read the head and bucket generation.
5. Return only if the selection remained consistent; otherwise retry a bounded number of times.

Metadata.BucketLifecycle.generation/1 derives the generation from the bucket record. The pinned release exports an object-head key helper. Its bucket fetch does not accept a consistency option, so the adapter retains the bucket record key in one place and uses the Concord backend directly for the linearizable read.

This adapter only reads metadata. All host content mutations go through ObjectService, which invokes the ESS-internal ObjectCommit path. Do not call the lower-level metadata commit directly to bypass blob publication, write Concord records, or copy ESS's transaction implementation.

Pass expected head revision, bucket generation, and stable operation identity through the supported metadata options at the actual object commit. Verify this behavior against the pinned dependency.

### Commit receipt versus current head

ObjectService.put does not promise the committed head revision in its public response at this baseline. A subsequent read may already see another writer's version.

Persist the operation identity and committed object version separately from any observed current head. Return a new reusable edit token only when it is proven to identify this operation's resulting head. Otherwise return the committed receipt with a superseded/current-head distinction and require a fresh read before the next edit.

In the pinned source, the conditional commit writes the head and creates its operation outbox record in the same Concord transaction. The adapter reads the outbox record's creation revision with linearizable consistency. It compares that revision and generation to a separate current-head read before issuing an edit token, including for an unversioned object whose version ID is `null`.

Do not label another writer's revision as the result of this edit.

## 8. The two MCP tools

The new knowledge file endpoint advertises exactly these tools. Existing compatibility/search endpoints are addressed separately in section 12.

### 8.1 knowledge.read

**Purpose:** Read the exact text of an existing file in a form suitable for an agent's context.

Inputs:

| Field | Contract |
|---|---|
| bundle | Configured bundle identity, subject to the authenticated scope |
| path | Exact canonical bundle-relative path |
| revision | Optional token selecting a previously read immutable version |
| start_line | Optional initial one-based line position |
| line_count | Optional bounded line count |
| max_bytes | Optional bounded response size |
| cursor | Optional continuation bound to the same file version; mutually exclusive with a new range selection |

Return:

- Raw text content, without injected line-number prefixes.
- Actual range and byte count, truncation indicator, and continuation cursor when needed.
- A version token tied to the source that was actually read.
- Object version/checksum and size where known.
- Parse diagnostics as supplemental information, never as a replacement for the source.

Default suggestions are 200 lines and 64 KiB per response, with a configurable 256 KiB response ceiling. These are service limits, not restrictions on what can be stored through S3.

Preserve UTF-8 boundaries, original line endings, and EOF behavior. Long individual lines must have a usable continuation or an explicit range-limit response; never silently cut invalid UTF-8. Do not invent a total line count if it was not calculated.

Pagination must remain pinned to the same version. If that version is no longer available, return version_unavailable instead of silently continuing from a newer file.

Read valid UTF-8 text independently of OKF parse success. Return a structured unsupported-media result for binary data; agents use S3 to download it.

### 8.2 knowledge.edit

**Purpose:** Modify an existing UTF-8 text file with explicit concurrency control.

Inputs:

| Field | Contract |
|---|---|
| bundle, path | Same scope and path contract as read |
| expected_revision | Required strong token from a read |
| request_id | Required stable idempotency identifier, scoped to the caller and bundle |
| edits | Non-empty list of exact old_text/new_text replacements |

For the first version, choose this single exact-replacement format. Do not add several patch dialects to the new schema. Existing legacy patch parsing may remain in compatibility code.

Rules:

1. Load the expected source selection and check all replacements against the original input.
2. Each old_text must match exactly once. Zero matches and multiple matches are structured errors.
3. All original ranges must be non-overlapping. Apply all validated edits together and commit one complete resulting object.
4. Preserve every unchanged byte. Do not round-trip the whole document through a YAML serializer.
5. For an already existing zero-byte text file, allow exactly one replacement with empty old_text; otherwise empty old_text is invalid.
6. A no-op still strongly validates that expected_revision is the current head and records an idempotent receipt. It returns changed=false without manufacturing a new object version. Computing an unchanged result from an old pinned source does not bypass a conflict.
7. Validate the result as UTF-8 and enforce configured edit/source limits. Do not reject a repair because the current file has invalid frontmatter.
8. The final expected-revision comparison happens in ESS, not solely in a process lock or PG transaction.
9. A missing target is not created. Use S3 Put for creation or complete replacement.
10. A supplied request_id with a different request fingerprint is rejected.

Suggested configurable limits: 100 replacements, 256 KiB total replacement input, and a 4 MiB source-file editing ceiling. Larger objects remain available through S3.

Result fields distinguish:

- Whether bytes changed and whether the operation committed.
- Stable operation receipt and committed object version.
- A reusable resulting revision when it can be proven, otherwise the need for a fresh read.
- Index state: queued, processing, ready, failed, or unavailable, with the relevant indexed version.
- Bounded change summary and parse diagnostics.

Do not return complete large documents automatically after an edit.

### Errors and recovery

Use structured error codes such as not_found, forbidden, invalid_path, invalid_utf8, unsupported_media, limit_exceeded, revision_conflict, version_unavailable, ambiguous_match, overlapping_edits, idempotency_conflict, and operation_pending.

A timeout after a possible commit is not a definite failure. Preserve the request identity and make retries recover the original result. Do not retry an uncertain write under a fresh operation ID.

## 9. PostgreSQL model

Use GSMLG.Repo and additive migrations. Names below describe proposed responsibilities; adapt exact schemas to the repository's conventions.

| Proposed table/domain | Responsibility | Rebuildable from current files? |
|---|---|---|
| gao_knowledge_bundles | Configured backend/prefix boundary and application identity | No; back up configuration |
| gao_knowledge_files | Exact path, observed generation/revision, size, MIME, digest, classification, tombstone/diagnostics | Yes |
| gao_knowledge_documents | Frontmatter projection, display fields, body projection, OKF identity | Yes |
| gao_knowledge_links | Source revision, raw target, resolved target, kind, fragment, diagnostic | Yes |
| gao_knowledge_index_states | Desired/indexed revision and profile, delivery/visibility state | Yes, with index rebuild |
| gao_knowledge_operations | Edit intents, stable request payload/reference, result receipts | No |
| gao_knowledge_scan_runs | Backend identity, scan state, durable page progress | Operational state |
| gao_knowledge_observations / inbox | Durable observations awaiting projection/index processing | Operational state |
| gao_knowledge_migrations / legacy mappings | Original IDs, target paths, verification results and cutover state | No |
| Existing sync/audit state | Retained compatibility and historical state | No |

Use a unique identity for backend generation, bundle, and exact path; do not assume a UUID path is required. Concept ID is the bundle-relative path without .md. Internal IDs may support indexing and legacy resolution but never replace that OKF identity.

A complete body projection in PostgreSQL is acceptable for local text search and previews. Treat it as derived data and associate it with its source revision. Keep binary assets out of that body column.

For values PG text/JSONB cannot represent, preserve the original object and record a diagnostic or a safe binary representation. Do not fail an entire scan or silently corrupt the source to fit a projection.

Replace document metadata and links together for one source revision. Workers use version/generation fencing and per-file scheduling so stale work cannot overwrite a newer durable observed/desired revision. A recently committed S3 change that has not yet been observed can still cause temporary projection lag; this is the documented eventual-consistency boundary.

## 10. Reliable indexing without inventing an ESS feature

ESS 0.9.1 has transient object notifications and an internal durable outbox for storage jobs. Neither is an already delivered generic change subscription for Gao Knowledge. [E8]

The required baseline is **durable reconciliation plus recoverable application writes**. It must be fully implementable in gsmlg_umbrella against the verified ESS dependency.

This baseline guarantees eventual convergence to the current committed object state after writes settle and successful scans/work complete. It does not promise a complete audit of every intermediate object version or exactly-once delivery.

### 10.1 Edits through Gao Knowledge

Before submitting the object:

1. Persist an operation intent in PG, including request fingerprint, expected revision, stable operation identity, and enough payload or a durable reference to reproduce the exact write.
2. Freeze all request-affecting values, including any generated version identifier, timestamps, and object metadata required for an identical retry.
3. Submit the conditional ESS operation.
4. In one PG transaction, record the result and persist/enqueue the corresponding projection/index work.
5. Recover incomplete intents after restart by resolving or retrying the same operation identity.

A fingerprint alone is not sufficient recovery data. This workflow is a recoverable cross-store operation, not a joint PostgreSQL/Concord transaction.

### 10.2 Direct S3 writes

Run a persistent reconciler for every configured bundle:

- Capture the backend identity and bucket generation.
- If either identity changes, invalidate old scan cursors and absence candidates and start a fresh scan. Never resume a pass across a bucket recreation or backend switch.
- Page through all objects under the exact bundle prefix.
- Inspect current heads as needed; a LIST row or unchanged ETag is not a strong revision.
- Persist each observed state change and its processing work atomically in PG.
- Persist page completion only after the observations for that page are durable.
- Resume after failure, then periodically begin a new complete scan from the start.
- Treat parsing failures as per-file diagnostics, not a failed corpus.
- Use PubSub/webhooks to accelerate observation, but never rely on them for correctness.

Use a configurable scan interval and bounded concurrency. Expose the last complete scan, outstanding work, and last indexed revision. Freshness depends on scan duration and worker progress; do not promise a fixed delay without measurement.

### 10.3 Deletions and racing scans

A partial or failed scan is not evidence of deletion. Only a completed pass creates absence candidates.

Recheck an absence candidate against the current store before removing its projection. Authorization failures, timeouts, backend changes, and malformed responses are not absence. Fence deletion work by bucket generation and known source state; concurrent recreation must converge back to the latest object.

A paginated listing is not a snapshot of the whole bucket. A following complete pass is required to cover writes that raced a prior pass.

### 10.4 Search integration

Retain the current local/external search separation. Queries read projections and configured search indexes; they do not download the entire S3 corpus for each request. [U5]

Use a source revision and index-profile version for each indexing operation. Treat provider accepted acknowledgements as delivery acceptance, not completed indexing.

Prefer provider-side conditional version updates. If the existing service cannot fence versions, use version-specific external document identities and map hits back to the current source revision. Reject stale hits and implement cleanup using the provider's actual supported API. Per-file task serialization alone does not stop an old in-flight external request from completing late.

Verify deletion behavior and the actual provider contract. If semantic search is unconfigured, report that state honestly; do not manufacture embeddings, scores, or a ready status. Keep the existing text search functional.

### 10.5 Optional ESS enhancement

A future general change feed should atomically record committed object changes and expose stable event IDs, opaque cursors, replay, retention, and consumer checkpoints.

It must cover internal writes and S3 PUT, COPY, completed multipart upload, deletes/delete markers, current-head version changes, and lifecycle changes. Uncommitted multipart chunks are not visible document updates.

A consumer acknowledges only after storing an event in its durable inbox. Acknowledged observation and completed indexing are separate states. Cursor expiry triggers reconciliation.

This feed and a high-level strong-snapshot/operation-result API would simplify the host adapter. They are upstream enhancements, not fictional prerequisites that prevent the current baseline from being implemented.

## 11. Migration from GaoNote

### 11.1 Deterministic path mapping

Inventory notes, labels/catalog settings, attachments, managed storage identities, API identities, soft-deleted state, audit history, and sync state.

Soft-deleted notes remain in the migration archive/retained legacy data and are not published into the searchable live bundle. Restoration is a separate explicit operation. Supporting files needed by live documents may still be copied independently; a deleted note's old ownership must neither resurrect the note nor remove a shared live file.

Default legacy document path: notes/<full-legacy-note-uuid>.md. Its supporting directory is notes/<full-legacy-note-uuid>/. Using the UUID as the initial filename avoids title collisions and unstable slug rules; normal new documents may use human-readable paths.

Allow an explicit migration path map for curated names. Persist the map before copying bytes. Reruns must choose the same paths and must never overwrite an unrelated target.

For each old attachment, preserve the mapping of attachment ID, API ID, storage_file ID, original key, original relative path, target path, MIME, byte size, and digest. A typical target is the note's supporting directory plus the original safe relative path.

Do not assume those IDs are equal. Where one legacy file is shared, record an explicit shared target or verified copies; no hidden ownership or cascade survives in the new model.

### 11.2 Portable fields and old labels

Use producer-prefixed extension keys for application identities and exact legacy values. The initial names are:

- x-gsmlg-legacy for the note/API identity and preserved historical fields.
- x-gsmlg-labels for exact key/value entries; preserve strings, empty values, case, and formatting-relevant values such as leading zeros.
- x-gsmlg-label-settings in root index.md for the portable label catalog, including descriptions, value types, colors, and metadata.

Do not reduce key/value labels to a set of tag names. Tags can be projected separately where useful without discarding the original representation.

Existing frontmatter takes precedence as authored content. Add missing migration fields carefully; preserve existing type, title, and nested extensions. If original fields conflict with proposed migration fields, record the conflict and retain both source values in the migration archive until an explicit mapping resolves it.

Migration inventories Markdown destinations and the known OKF reference fields `resource`, `sources[].resource`, `computation`, `executor.resource`, `attester.resource` and `superseded_by`. Mapped references in authored YAML are changed at their scalar positions and verified by reparsing. A conversion that cannot preserve the surrounding authored bytes blocks with its field and target. The inventory includes references to retained attachments of deleted owners. Before copying, validate generated and authored paths together with occupied keys using the portable archive namespace.

For legacy content without frontmatter, create an OKF envelope with type Note, the legacy display title, and required migration extensions, followed by the original body. Do not infer a semantic type from labels.

When an existing valid frontmatter mapping has no type key, add type Note for the migrated legacy note while preserving all other authored fields and text. An existing empty or invalid-shaped type produces an explicit migration diagnostic and classification decision; do not silently omit that old note from the concept projection. This type insertion is a legacy-note conversion rule, not a rule for arbitrary S3 uploads.

Malformed existing frontmatter needs a migration diagnostic and repair decision; do not prepend a second frontmatter block and claim success.

### 11.3 References and byte verification

Rewrite only references whose target mapping is known. Use Markdown-aware parsing for link destinations, reference definitions, and relevant embedded content; avoid global string replacement.

Verify every migrated supporting file's raw-byte digest. Keep original document bytes in the migration archive and record intended text transformations so a changed Markdown digest is explainable.

Unresolved links remain visible diagnostics. A known legacy attachment missing its bytes is a migration failure for that item, not an optional broken link to ignore.

Preserve legacy metadata not represented by the new document in the portable extensions or explicit migration archive. Do not drop a field merely because no PG projection column uses it.

### 11.4 Phases and rollback

1. **Plan/dry-run:** enumerate source data, stable target paths, collisions, missing bytes, and expected transformations. This planning pass may run while the old service is active.
2. **Freeze:** before the authoritative inventory and any actual copying, quiesce legacy writers and sync and protect the selected source objects from external mutation. Record the source checkpoint and keep migration targets unavailable to other writers until activation.
3. **Copy/stage:** write targets with create-only conditions and durable item status. On resume, verify an existing migration-owned target against its recorded revision/digest; do not overwrite an unrelated or externally changed target.
4. **Verify:** validate source checkpoint stability, object digests, note mappings, labels, references, parse results, soft-deleted exclusions, and counts. A changed source invalidates this frozen migration run and requires an explicit re-plan; it is not silently skipped.
5. **Cut over:** while writers remain quiesced, complete verification and switch the configured runtime to Gao Knowledge.
6. **Retain:** preserve old tables, original objects, mappings, and the cutover checkpoint through the documented retention window.

The baseline is an offline migration during the copy/verify/cutover window. Online pre-copy with later delta updates is not claimed: it would require source revisions, conditional refresh of migration-owned targets, deletion deltas, and conflict handling beyond a create-only copy.

Do not copy objects during an Ecto schema migration. Provide separate resumable Mix tasks and release-callable functions. SQL schema migration must not require a reachable S3 endpoint.

After cutover, new writes exist in the file model. Returning to an old binary requires an explicit data reconciliation/restore plan; changing a feature flag alone is not a complete rollback.

## 12. Legacy API and sync policy

Make the cutover policy explicit in configuration and migration output.

### New endpoint

The Gao Knowledge file endpoint exposes exactly knowledge.read and knowledge.edit. Existing search routes/APIs remain separate. No hidden attachment tools are added to this endpoint.

### Legacy note and Agent Note APIs

Provide a bounded compatibility mode:

- Before the migration freeze, existing writers use the old model. During the frozen copy/verify/cutover window, they receive an explicit maintenance response and cannot mutate the source snapshot.
- After cutover, legacy read/search routes may resolve existing identities through migration mappings and the new file projection.
- Return the current raw Markdown file for legacy content reads and document that frontmatter is now part of that file.
- Legacy mutation endpoints default to a clear migration/read-only response after cutover. They must never resume writing retired SQL notes or deleting file directories.
- If a write adapter is explicitly implemented, it must preserve unknown OKF metadata, use the same conditional storage operation, and have separate tests. It is not required to add that adapter merely to preserve a broad old tool surface.
- Redirect old attachment-download identities through verified file mappings during the compatibility window. Do not retain attachment ownership as the live domain model.

### Sync v1

Retain its schema, canonical hashing, historical records, and existing fixtures unchanged. Do not append path/frontmatter fields under the same protocol version.

For a migrated bundle, default to disabling v1 publishing/applying with an explicit incompatibility state. Complete the cutover only after old workers and leases have quiesced. Never silently export a partial representation as a fully synchronized OKF bundle.

A future versioned filesystem sync protocol is separate work. S3 remains the shared network access mechanism for this release.

## 13. Application rename, UI, and configuration

Create the new application/namespace and update dependency references, supervision, release inclusion, configuration modules, routes, telemetry, tests, and documentation. A temporary legacy module shim is acceptable if it does not create a second writer or application instance.

Use the existing Repo. Add new projection/state tables without casually renaming legacy tables referenced by storage deletion guards or sync pins.

The admin UI should present:

- A knowledge bundle and directory/file browser.
- Markdown editing with the same read/edit concurrency rules.
- Supporting-directory files and referenced files as separate views.
- Metadata, parse/link diagnostics, and index freshness.
- Migration progress and explicit legacy/sync status.
- New product naming and redirects where practical.

Use the project's existing Duskmoon components and asset pipeline. Reuse storage upload/copy/delete operations for UI file actions rather than adding new MCP tools.

Update TOML defaults, validation, setup, runtime ordering, development configuration, and operator documentation together. In particular, the old GaoNote storage_path setting represented an attachment namespace; do not reinterpret it silently as a new filesystem root.

## 14. Acceptance contract

The following scenarios are release gates for the implemented scope.

| ID | Scenario | Required evidence |
|---|---|---|
| A01 | Minimal OKF concept, unknown type, empty body, optional title | Accepted/classified correctly; raw bytes preserved |
| A02 | Ordinary Markdown, malformed frontmatter, binary file | Stored and accessible; diagnostics/classification are correct |
| A03 | Reserved files, root metadata, hidden objects | Correct conformance and export behavior |
| A04 | Relative/root-relative links, parent traversal, percent encoding, fragments | Correct resolution and no cross-bundle access |
| A05 | Unknown nested fields, comments, CRLF, EOF, Unicode | Unchanged bytes survive read/edit/export |
| A06 | Two agents edit the same revision | Exactly one wins; the other receives a conflict |
| A07 | A→B→A content changes or delete/recreate | The old revision remains invalid despite equal content |
| A08 | Multi-replacement edit with a missing, ambiguous, or overlapping match | No partial write |
| A09 | Successful commit with a lost response; same-ID retry | Original result recovered without a second edit |
| A10 | Same request ID with different content | Idempotency conflict |
| A11 | Paginated/range read while another writer changes the object | One pinned source version or explicit unavailability |
| A12 | S3 client PUT/COPY/DELETE/completed multipart | Current state eventually appears correctly in PG/indexes |
| A13 | Crash after object commit but before PG completion | Intent recovery/reconciliation restores convergence |
| A14 | Dropped notifications and process restart | Correctness survives through durable scanning |
| A15 | Partial listing, failed HEAD, changed backend, concurrent recreation | No inferred mass deletion or cross-backend corruption |
| A16 | Stale projection and external index requests finish late | Latest revision remains authoritative; stale hits rejected |
| A17 | Delete a note with files referenced elsewhere | Supporting/shared files remain intact |
| A18 | Clear rebuildable PG projections | Rebuild succeeds without deleting durable runtime state |
| A19 | Migration rerun, duplicate titles, source fencing, soft-deleted notes, ID differences, missing bytes | Deterministic mapping, no overwrite or resurrection, explicit item failure |
| A20 | Existing labels/catalog and frontmatter | Values preserved, no silent downgrade to tags |
| A21 | Export/import on a quiesced bundle | Paths and bytes round-trip; no mandatory private manifest |
| A22 | Legacy APIs and sync after cutover | Explicit documented behavior; no old writer reactivated |
| A23 | Clean dependency bootstrap and OTP release boot | Locked ESS listener/core, one Concord host, PTY local store retained |
| A24 | New tools/list | Exactly knowledge.read and knowledge.edit |
| A25 | Authentication and configured bundle boundary | Readonly/write scope consistent across actual interfaces |

Run network-level S3 tests against the real ESS listener and its real metadata backend. Use deterministic worker draining/scan triggering in tests rather than long sleeps. Mocks are useful for fault injection but are not proof of ESS interoperability.

Include actual storage conditions, worker restarts, and response-loss scenarios. For optional semantic services, record whether the real service was exercised; an unavailable provider must not be reported as tested.

## 15. Delivery sequence

1. Prove the pinned ESS embedding/listener/revision contracts in the host environment.
2. Establish the new app boundary and canonical file/path model.
3. Implement OKF parsing, projections, and raw-file preservation.
4. Implement and test read/edit, strong conditional commits, and durable operation recovery.
5. Implement reconciliation, indexing, and explicit freshness reporting.
6. Implement migration, compatibility cutoff, and ordinary-file redirects.
7. Finish the directory-oriented admin UI and configuration/release integration.
8. Execute the acceptance matrix and write the operator/runbook and evidence report.

The first step is deliberately early: packaging or revision assumptions should fail in a small real integration exercise before a large refactor depends on them.

## References

[O1]: https://github.com/open-knowledge-format/open-knowledge-format/blob/527e81aff55992be21507e97004286789126f88c/SPEC.md
[U1]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg_gao_note/lib/gsmlg/gao_note/mcp/tools.ex
[U2]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg_gao_note/lib/gsmlg/gao_note/compat/content_patch.ex
[U3]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg_storage/lib/gsmlg/storage/s3_client.ex
[U4]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/docs/storage/README.md
[U5]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg_gao_note/lib/gsmlg/gao_note/compat/index.ex
[U6]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg_gao_note/lib/gsmlg/gao_note/sync/protocol.ex
[U7]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/AGENTS.md
[U8]: https://github.com/gsmlg-dev/gsmlg_umbrella/blob/1627660e1d695790b2bf7038d1e50bf6a7b78139/apps/gsmlg/lib/gsmlg/command_platform/pty_session_record.ex
[E1]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/README.md
[E2]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/README.md
[E3]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/mix.exs
[E4]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service_s3/mix.exs
[E5]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/lib/ex_storage_service/object_service.ex
[E6]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/lib/ex_storage_service/metadata/object_commit.ex
[E7]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/lib/ex_storage_service/metadata/backend/concord.ex
[E8]: https://github.com/gsmlg-opt/ex_storage_service/blob/e041054ad2c8be4d40d990d258e6449d353ba050/apps/ex_storage_service/lib/ex_storage_service/metadata/models/job.ex

