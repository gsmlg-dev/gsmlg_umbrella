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
download starts. If the upstream fails mid-transfer, the connection ends
without a second response. Clients can resume with a new range request.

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
