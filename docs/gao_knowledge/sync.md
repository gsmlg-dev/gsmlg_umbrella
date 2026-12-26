# Gao Knowledge offline sync v1

Configure the client with the admin HTTPS base URL, the bundle ID, and the
path-style S3 endpoint for that deployment. Use AWS SigV4 in region
`us-east-1`. Use HTTPS or a trusted local channel for both connections. See the
[operator runbook](operator-runbook.md#bootstrap-and-start) for the embedded
ESS listener, dedicated bucket policy and configuration. Apply migration
`20261212000000` and wait for a complete reconciliation after upgrading.

## Access

Send JSON POST requests to
`/api/gao_knowledge/sync/v1/{bundle}/{action}` with `Accept: application/json`,
`Content-Type: application/json` and `Authorization: Bearer <sync-token>`.
Keep bearer tokens, signed cursors and S3 secrets out of URLs and logs.
Browser requests must also pass the admin MCP Origin allowlist.

An operator issues a dedicated, expiring, DB-backed token on the admin node
for an authorized account. Use the returned token only through a protected
credential handoff. Never print the return value in the console. For example,
inside a trusted provisioning function, bind the result of
`GSMLG.AdminWeb.Guardian.encode_and_sign(user, %{"gao_knowledge_bundles" => ["team"]}, token_type: "gao_knowledge_sync", ttl: {1, :day})`
to `{:ok, token, claims}`. Reissue for the same user on expiry. Use
`GSMLG.AdminWeb.Guardian.revoke/1` for revocation. Ordinary login tokens,
refresh tokens and missing bundle grants cannot authorize sync.

Provision separate S3 credentials per account. For bundle `team` rooted at
`gao-knowledge-team/docs/`, grant only the following object permissions.

| Actions | Resource |
|---|---|
| `s3:GetObject`, `s3:GetObjectVersion` | `arn:aws:s3:::gao-knowledge-team/docs/*` |
| `s3:PutObject` | `arn:aws:s3:::gao-knowledge-team/.gsmlg-sync/v1/team/<actor>/*` |

Compute `<actor>` with `GSMLG.GaoKnowledge.Bundle.identity(user.id)` on the
server. With an empty bundle prefix, use a dedicated bucket and explicitly deny
reads of the hidden staging prefix. Do not grant writes or deletes on visible
keys. Clients need no bucket listing permission. The API never accepts an
arbitrary staging or destination S3 key. Operators may remove completed or
abandoned staging objects after checking outstanding intents. Keep the staged
object until the client has a terminal receipt. Staging cleanup is manual.

## Build and advance a replica

1. POST `baseline` with `{"limit":100}`. The limit defaults to 100 and can be
   1–500. Send `{"cursor":"<cursor>","limit":100}` to the same action while
   `complete` is false. A baseline contains every visible file, including
   unreferenced binaries. Paths are exact and relative to the bundle. Hidden
   components are outside the OKF library. Do not normalize names.
2. Keep a provisional inventory until all pages arrive. The server reads the
   last observation of each path at the first page's fixed journal checkpoint.
   A partial baseline cursor cannot start a change pull. Preserve local files
   on interruption, error or expiry. Never infer a deletion from a partial page.
3. Save the final baseline cursor with the inventory. POST `changes` with
   `{"cursor":"<cursor>","limit":100}`. Apply entries in response order. Each
   pull fixes an upper checkpoint, including across retries of continuation
   pages. When `complete` is true, the returned cursor starts the next pull.
   Persist each cursor atomically with its applied page or durable pending work.
   Use `operation_id` to recognize repeated observations.
4. Keep local edits and the last agreed revisions separately. If both sides
   changed, preserve the local bytes, retrieve the remote version and ask the
   user to resolve the conflict. Continue syncing independent paths.

Example final baseline page, with opaque values abbreviated

```json
{
  "scope": "<scope>",
  "entries": [
    {"kind":"upsert","operation_id":"<operation>","path":"figures/a.bin","revision":"<revision>","size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}
  ],
  "complete": true,
  "cursor": "<cursor>"
}
```

A deletion in `changes` has the shape
`{"kind":"delete","operation_id":"<operation>","path":"figures/a.bin"}`.
When a file replaces a directory, a directory replaces a file, or a path
component changes only in case or Unicode normalization, the journal records
the conflicting paths' confirmed deletions before the new file. These events
may span pages. Clean up empty implicit directories as needed. If a directory
still contains local work, preserve it and surface a conflict. A baseline
already in progress continues to use its original checkpoint.

A successful sync commit records its exact ESS transition alongside the
receipt. If the PostgreSQL transaction fails after ESS commits, later
observations check for earlier ESS receipts on the same key and on conflicting
paths in the same storage generation. The feed records these revisions in
commit order. Retrying the original request then returns its receipt without
publishing another change. This also covers a file becoming a directory and
then a file again before the first receipt is recovered.

Reconciliation picks up changes made through Admin, GraphQL, MCP and direct
S3 writes. A scan starts every 30 seconds by default, plus time for
listing pages, confirming absences and clearing any backlog. A scan can
coalesce intermediate writes to the same path. An interrupted listing cannot
produce deletions from missing entries. A subsequent full pass checks each
absence against ESS. The feed describes observed state, not an audit history.

## Read bytes

POST `download` with
`{"scope":"<scope>","path":"figures/a.bin","revision":"<revision>"}`.
A successful response supplies `bucket`, `key`, `version_id` and `sha256`.
Use a signed S3 GetObject with that exact key and VersionId. The string
`"null"` denotes an unversioned object. Enabling versioning can retain that
object after the next write. The server also checks its original commit
revision because a later unversioned write can reuse the same version ID.
The head can change between selection and GET. Download to temporary storage, check both length and SHA-256 against
the inventory, then atomically install the file. On a missing version, short
read or digest mismatch, discard the temporary bytes, retain local edits and
pull the latest observation. Never substitute the current head silently.

## Write bytes

Generate a fresh globally unique `request_id` for each logical commit. Persist
it with the complete JSON request before sending. A request ID is a nonempty
UTF-8 string of at most 256 bytes. The examples below publish the three bytes
`abc`.

POST `stage` with

```json
{"scope":"<scope>","request_id":"<uuid>","size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}
```

The result contains `bucket` and `key`. PUT those bytes with S3 to that
exact hidden key. A retry of the same stage request returns the same locator.
The server checks length and the lowercase SHA-256, binds the immutable ESS
blob in a durable intent and verifies it at publication. Changing the staged
key's contents cannot substitute a different blob in a saved intent.

POST `commit` with one of these bodies. Use the same scope, request ID, digest
and length used for staging. Deletion skips staging.

```json
{"action":"create","scope":"<scope>","request_id":"<uuid>","path":"figures/a.bin","size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}
```

```json
{"action":"replace","scope":"<scope>","request_id":"<uuid>","path":"figures/a.bin","expected_revision":"<revision>","size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}
```

```json
{"action":"delete","scope":"<scope>","request_id":"<uuid>","path":"figures/a.bin","expected_revision":"<revision>"}
```

ESS checks absence for creates and the actual head revision for replacements
and deletions at commit time. Deleting and recreating identical bytes changes
the revision. A success returns `committed: true`, `request_id`, `operation_id`
and either a new `revision` or `deleted: true`. A receipt describes that operation
even when a newer write already exists.

## Retry and recovery

POST `receipt` with `{"scope":"<scope>","request_id":"<uuid>"}` after a lost
response. It can finish a pending intent from the durable ESS receipt. Replaying
an identical commit also returns its original outcome. A different request
under the same account, bundle and request ID is rejected. Validation and
incomplete staging can fail before any intent exists. Reuse the original
request only for an identical retry. PostgreSQL retains accepted intents until
settled and terminal receipts indefinitely, including through projection
rebuilds. Back up the database and ESS together.

| HTTP | Error | Recovery |
|---|---|---|
| 202 | `operation_pending` | Retry receipt lookup with backoff. Keep the staged bytes and original ID. |
| 400 | `invalid_input`, `invalid_path`, `invalid_cursor` | Correct the request. Restart a baseline for an invalid cursor. |
| 401, 403 | Authentication, grant or Origin failure | Obtain authorized access for this account and bundle. |
| 404 | `not_found` | No receipt was found. Replay the exact original commit. |
| 409 | `scope_changed` | Verify the endpoint, bundle, generation and account. Start a fresh baseline. |
| 409 | `revision_conflict` | Keep both versions. `current` gives the observed remote file, null for absence, or is omitted if unavailable. Reconcile before using a new ID. |
| 409 | `namespace_conflict`, `idempotency_conflict` | Resolve the file/directory collision or inspect the original request. Use a new ID for a different operation. |
| 409 | `staging_mismatch` | Check the receipt. If absent, finish uploading the correct bytes. A terminal failure requires a fresh ID and stage. |
| 410 | `version_unavailable` | Pull the latest revision and verify fresh bytes. |
| 410 | `cursor_expired` | Rebuild the provisional inventory without discarding local work. |
| 503 | `sync_not_ready`, `unavailable` | Retry after a full scan or storage recovery. |

Cursors are signed and bound to the deployment key, account, bundle,
backend, bucket generation, scan epoch and pagination phase. A completed
pull renews the 24-hour cursor lifetime. A rebuild invalidates old cursors.
The journal retains observations until rebuild or a storage identity change.
After a snapshot restore, rebuild each affected projection before admitting
sync traffic. Use a distinct admin signing secret for each deployment and
rebaseline clients when rotating it.

## Reproduce the two-client check

Follow the [staging setup](operator-runbook.md#staging-checks) with an isolated,
migrated PostgreSQL database. Run `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_knowledge_flow.exs`.
The test starts a loopback HTTP server for the admin routes and a separate
signed S3 listener. Two test replicas use independent accounts, scoped S3
identities, local directories and cursors. They pull one entry per page,
stage offline edits, retry an interrupted pull from its saved cursor, resolve
a stale write, exchange binary files, delete a supporting file and switch
between a file and a nested directory at the same path. A fresh
client downloads the final baseline. The test compares both replicas' inventories
and every file on disk with that baseline. Separate failure tests abort PostgreSQL completion
after an ESS commit and let a second writer commit before the first receipt
is recovered. Both changes must appear exactly once and in order, including
when a deleted file is recreated with identical bytes.
