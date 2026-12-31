# S3 storage and the admin browser

S3 is the source of file bytes, file metadata and directory markers. Runtime
storage operations do not read or write the legacy `storage_files` or
`storage_folders` tables. The original [storage PRD](prd.md) describes the
superseded SQL catalog design.

## Browsing and configuration changes

Opening `/storage`, refreshing the page or pressing Refresh performs a new
paginated S3 `ListObjectsV2` scan. The complete successful snapshot is cached in
the authenticated user's session process and shared by their browser tabs.
Folder navigation, search and pagination use that snapshot. Closing the session
discards it.

The browser displays objects uploaded outside GSMLG as well as managed files,
using their exact S3 keys, sizes and modification times. Empty folders are real
zero-byte objects with keys ending in `/`. The `.gsmlg-storage/` namespace is
reserved and hidden from the browser.

A failed scan retains the last successful snapshot from the same backend and
displays an error. A bucket, endpoint, region or credential change invalidates
the old snapshot. Late results cannot replace a newer refresh or populate the
new bucket with the previous bucket's objects. Detail links and mutations carry
the backend identity; stale actions require refreshing the listing.

Storage → S3 Configuration persists the connection settings. Changing the bucket or endpoint selects a different backend. Copying existing payloads and manifests is a separate storage transfer.

## Public downloads

`/files/:id` and `/files/:id/v/:variant` stream data from the same S3 backend
that supplied the active manifest. HEAD returns manifest headers without
fetching the data object. A single byte range goes to S3 as one
normalized range. Invalid ranges return 416 before the data GET. A matching
`If-None-Match` returns 304. A stale `If-Range` selects a full response.

The S3 endpoint must honor byte ranges with 206 and the matching
`Content-Range`. A mismatched range or manifest length returns 502 before
download starts.

After an upstream disconnect, public downloads and Browser artifact
downloads can resume at the first byte the sink has yet to accept. This
requires a single strong S3 ETag and an exact length. The first GET can
close after headers without delivering a byte. Each continuation must
deliver data before another retry. Up to two signed GETs can fetch the remainder of the
original range on the same backend. Each sends `If-Match` and requires 206,
the same ETag, the exact remaining length and a matching `Content-Range`.
The downstream response starts only once. A failed precondition, invalid
response, downstream write failure or exhausted retry budget ends the
transfer. Clients can issue a new range request.

## Managed identities and cleanup

Managed file metadata is stored at
`.gsmlg-storage/objects/<storage-file-uuid>.json`. Each versioned manifest retains
the original UUID, object key, filename, verified MIME type, size, checksum,
metadata, variants, uploader, lifecycle status and timestamps. Managed UUID URLs remain stable. Files uploaded externally do not
need a manifest to appear in the browser.

Uploads write a recoverable `processing` manifest before uploading bytes, then
mark the manifest `active`. The cleanup worker reads S3 manifests, recovers
expired intents, retries image variants and purges retained tombstones. Its
bounded batches rotate between objects so protected or failed entries cannot
starve later work. No SQL inventory or committed Styx recovery job is required
to discover an interrupted upload.

### Bounded cleanup

Each tick lists only `.gsmlg-storage/objects/` with S3 ListObjectsV2. The
backend must support ordered keys and `StartAfter`. A tick reads up to four
pages of 50 keys, one manifest at a time. Each manifest GET, including the
locked reread, has a 1 MiB limit. Corrupt or oversized manifests are counted
as failures and left untouched. Inspect those separately.

The first of 100 recovery/purge attempts, 50 image candidates or four pages
ends the batch. The next tick resumes after the last visited key even if
it was deleted. With more work, the worker waits at most five seconds.
After a full sweep it waits the configured cleanup interval. An insertion
before the cursor is picked up during the next sweep. A failed listing
keeps the last completed page for retry after the normal interval. Invalid
or stalled pages, a backend change or a worker restart reset the cursor.
The cursor lives in memory and contains a backend fingerprint and key.
Keep it out of logs.

`GSMLG.Storage.CleanupWorker.run_cleanup/0` runs one batch. To step through
a catalog manually, call `run_batch(nil)` and pass each returned cursor to
`run_batch/1` until `{:ok, nil}`. On `{:error, reason, cursor}`, investigate
the listing error before resuming. Each completed batch emits
`[:gsmlg, :storage, :cleanup]` with page, scanned key, manifest/recovery
failure, recovery attempt and image candidate counts. Image generation is
asynchronous. The candidate count does not measure successful uploads.

Image retries use one sequential task per batch and recheck the current
manifest under the object lock. Only missing configured variants are
generated. SVG, oversized and disabled sources consume no image slots.
When a verified image exceeds the decoder's header limits, the optional
`variant_skip` field records the policy version and original SHA-256.
Changing the checksum or policy makes it eligible again. Transient failures,
integrity mismatches and unverified originals get no permanent marker.

For a full synthetic sweep, run the following check from the repository
root. It generates ordered keys on demand and samples process memory after
each batch. This excludes native image memory and ESS server memory.

```sh
STORAGE_CLEANUP_SCALE=1 mix test apps/gsmlg_storage/test/gsmlg/storage/cleanup_worker_test.exs
```

The isolated run on 2026-12-30 processed 1,000,000 synthetic manifests
in 5,000 batches. Peak process memory sampled at batch boundaries was
110,232 bytes after 10,000 entries and 110,944 bytes after 1,000,000.
This measures retained process memory between batches. It excludes
off-heap payload bytes and cannot detect transient in-batch peaks.
The [versioned bucket drill](image-audit.md#local-acceptance-drill)
also checked ordered pagination against a signed ESS endpoint.

Browser deletion removes S3 objects immediately. Managed original deletion includes variants and leaves a recoverable tombstone if S3 deletion fails. Internal `Storage.delete/1` continues to soft-delete for retention-based cleanup.

GaoNote has been retired. Ordinary upgrades preserve populated product sources. An explicit manual retirement can later remove the product's tables and identified legacy catalog rows after transfer verification. Inventory its referenced IDs, manifests, original keys and variants before that upgrade. External object cleanup belongs to the storage operator. See the current Knowledge runbook for the upgrade boundary. [Gao Knowledge operator runbook](../gao_knowledge/operator-runbook.md#gaonote-retirement-and-upgrade)

## Upgrading an existing installation

Back up the database and bucket and stop old application writers. Run the new
release's SQL migrations:

```sh
./bin/gsmlg_umbrella migrate
```

`migrate` starts only the repository and its database dependencies. It does not
start the application, export storage data or connect to S3, so an unavailable
bucket cannot block unrelated SQL migrations. The required retirement SQL migration preserves populated GaoNote sources and completes normally. Empty retired tables are removed automatically. A separately selected manual purge can delete the retained product data and identified legacy catalog rows after transfer verification. Shared storage tables and other records survive.

When upgrading from the SQL storage catalog, explicitly export the legacy
metadata once S3 is available, before using the new S3-only storage runtime:

```sh
./bin/gsmlg_umbrella eval 'GSMLG.Release.migrate_storage()'
```

This separate operation exports legacy file/folder metadata to S3 using the
configured bucket and credentials. It preserves the original UUIDs, keys and
timestamps, verifies active object sizes, and resumes without overwriting an
existing file manifest. Missing active bytes, conflicting keys, malformed
manifests or S3 errors stop the export. Only a complete export writes
`.gsmlg-storage/migrations/catalog-v1.json`.

The retained SQL tables are historical backup/export sources after the upgrade.
New files exist only in S3, so rolling back to a release that needs SQL file
records also needs a matching database/bucket restore. Switching to a different
bucket requires copying both payloads and manifests to retain managed file access.

The runtime needs S3 list, read, write and delete access for the configured
bucket, including the reserved manifest namespace. This document describes the
upgrade procedure; it does not establish that a production export or deployment
has run.
