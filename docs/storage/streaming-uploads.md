# Bounded file uploads

## Data flow

LiveView sends 64 KiB chunks. Both storage and Gao Knowledge use the same
writer. It acknowledges each chunk after a successful local file write and
checks the declared length again at close. The upload channel owns the
staged file and its disk reservation through form submission. A failed
entry stays available for retry or cancellation. Successful entries are
consumed once. A cancelled or incomplete upload is discarded.

`GSMLG.Storage.upload/4` accepts a file path, a Plug upload, or
`{:stream, filename, byte_count, chunks}`. Supply a lazy enumerable of binary
chunks of at most 65,536 bytes. A one-shot input is staged to disk once and
deleted after the call, including on error. The existing binary tuple API
is still available to callers that already own the bytes.

For a regular file the storage layer checks the size before reading. It keeps
one descriptor open across MIME inspection, SHA-256 calculation and upload.
Text validation spans chunk boundaries. The preflight retains only digests
and offsets per part. Reads are positional, so replacing the path cannot
redirect an active transfer. The producer verifies each signed part again
before yielding its final chunk and checks the end of the file.

A file up to 5 MiB uses a streamed PUT. Larger transfers send sequential
S3 parts. The part size starts at 5 MiB and grows above 200 MiB so a file
needs at most 40 parts. The 5 GiB limit uses 128 MiB parts. All reads
remain bounded at 64 KiB, including on replay.

This keeps multipart cleanup in the embedded ESS within Concord's
128-operation transaction limit. On the pinned ESS version a 103-part
upload reached publication and then returned HTTP 500 during part cleanup.
A failed completion alone cannot prove an object is absent. Managed uploads
verify ambiguous publication as described below.

On a transient error such as 503, the SDK can resend the same numbered
part with the same upload ID. Each attempt reads the pinned source again
and checks its original digest. HTTPFetch can report `:einval` while
activating a closed socket. A replayable numbered part can use the same
SDK retry policy in this case. Attempt telemetry preserves the socket
error. Each numbered part gets at most three attempts. A socket write times out
after 5 s without progress, or sooner if the caller sets a shorter limit.
Slow transfers can take longer as long as writes progress. The client still
allows 60 s per request by default, including server processing, and 183 s
per part including SDK backoff. A terminal part failure triggers a best-effort
abort. Configure the bucket to expire incomplete uploads after node loss.

Completion gets a single attempt. ESS verifies, hashes and assembles the
whole object before responding. The default completion timeout scales at
60 s per GiB with a 60 s floor and 300 s ceiling. A non-default client
timeout stays unchanged. This budget applies only to multipart completion,
outside the database lock. The `[:gsmlg, :storage, :complete_multipart]`
event measures the call before any confirmation read.

### Ambiguous writes

The SDK can lose the response to a successful write. Connection resets,
HTTP 500, 502, 503 or 504, malformed XML and response size limits can all
leave publication uncertain. A multipart completion can also return HTTP
200 without a usable ETag. For these responses the writer checks the
original backend before publishing or compensating. It never repeats
an ambiguous payload PUT, multipart creation, completion or manifest
update. It leaves the multipart upload intact while completion is uncertain.

* For a fresh UUID key, a signed GET after an uncertain PUT or multipart
  completion must yield exactly the preflight length and SHA-256. Hashing runs
  outside the object lock, with a 300 s request budget and 60 s read idle
  limit. A pre-existing key or thumbnail could already contain matching bytes
  and cannot use this recovery path.
* Manifest writes compare the complete serialized bytes on the captured
  backend, including the timestamp and claim. The check uses a shared 5 s
  request budget and a 1 MiB limit per GET. A prior generation with the same
  checksum fails.
* A confirmation GET can arrive before the original operation finishes.
  For multipart completion and manifest writes, a 404, HTTP 500, 502, 503
  or 504, or a transport failure before receiving a usable response allows
  one more GET within the original budget. The delay is 1 s for multipart
  completion and 200 ms for manifests. Single-part payload PUTs use one
  probe. A different manifest, a conflicting digest or a failed payload
  stream ends the check without another GET.
* A fresh ordinary upload creates its processing manifest with
  `If-None-Match: *`. After a service 503 or an ambiguous transport
  failure without an HTTP status, two signed GETs must both return 404
  with `NoSuchKey` before one more conditional creation of the exact same
  bytes is allowed. Both attempts require a backend that enforces
  the condition atomically. Neither can overwrite a later activation.
  A failed second creation, including a 412, requires a final exact
  readback. The conditional recovery and its reads share the original
  5 s confirmation budget. This exception excludes browser claims,
  updates and missing buckets.
* Publication still requires the matching live intent under lock. If evidence
  is missing or disagrees, ordinary uploads return an indeterminate result
  and leave any processing record for expiry recovery. Definite failures only
  compensate the matching processing record. A replacement or already active
  record is preserved.

The event `[:gsmlg, :storage, :write_confirmation]` reports the operation
and whether it was confirmed. `[:gsmlg, :storage, :confirmation_read_retry]`
reports the operation, HTTP status if available, and delay before another
read. `[:gsmlg, :storage, :manifest_create_retry]` counts conditional
creation retries. `[:gsmlg, :storage, :multipart_create_error]` reports
the category and HTTP status of a failed multipart initiation. These
events omit keys, payloads and authorization data.

Ordinary catalog reads handle a disconnect after the GET headers separately.
The reader discards the partial manifest, waits 150 ms and issues at most
one fresh GET on the captured backend within the remaining client timeout
(capped at 60 s from the start of the read). It never appends bytes from
another generation. The event `[:gsmlg, :storage, :catalog_read_retry]`
records the delay. Cleanup and write confirmation keep their own limits.

Gao Knowledge retains its 32 MiB limit. Its disk-backed reader feeds the
existing create-only ESS operation with a pinned bucket generation. Browser
artifact PUTs keep their capability, content length, digest and expiry checks.

### Browser finalization

Each attempt uses a new reservation, token and object key. Consuming the
token and claiming finalization are separate conditional updates. A short
storage transaction records a claim on the processing manifest. File
inspection, hashing and the S3 payload PUT run outside that transaction.
A second transaction rechecks identity, backend, expiry and cancellation
before activation. Manifest requests still run under the object lock.
The Browser row moves to verified only for the matching reservation.

A duplicate or stale completion returns HTTP 409 without revoking the winner.
A digest mismatch rejects the artifact with HTTP 422. On HTTP 503 request
a fresh target for the same artifact after backoff. Never replay the spent
capability. Temporary failures can leave a processing manifest until expiry
recovery. Restore access to the original backend before cleaning it up.

## Capacity

The per-node defaults for `gsmlg_storage` are configurable using the
`upload_slots` map with atom keys.

| Key | Slots | Lifetime |
| --- | ---: | --- |
| ingress | 10 | LiveView upload channel through consumption, or one Browser artifact PUT |
| transfer | 4 | Source validation through commit |
| variant | 2 | One image job or one sequential background retry batch |

Saturation rejects additional requests without queueing file contents.
Background cleanup retries missing variants. The storage upload form respects
the smaller of the configured file limit and 5 GiB.

### Disk admission and deployment

Give each node its own private, disk-backed directories. The following
Compose fragment assumes a dedicated 12 GiB volume with a hard filesystem
quota provisioned on the host. Create the host directory with mode 0700
and ownership matching the release user before starting the container.

```yaml
services:
  gsmlg:
    volumes:
      - /srv/gsmlg/upload-node-1:/var/lib/gsmlg/uploads
    environment:
      PLUG_TMPDIR: /var/lib/gsmlg/uploads
      GSMLG_UPLOAD_RESERVATION_DIR: /var/lib/gsmlg/uploads/browser
      GSMLG_UPLOAD_DISK_BYTES: "8589934592"
      GSMLG_UPLOAD_DISK_MIN_FREE_BYTES: "268435456"
```

Verify the mount type, quota and available space inside the container.
Avoid tmpfs for production staging because file pages consume memory.
By default ordinary files use `gsmlg-staging` under `PLUG_TMPDIR` or the
system temporary directory. Browser reservations default to
`gsmlg-storage-uploads` under the system temporary directory. Keep paths
stable across restarts. The storage worker checks both directories on
startup. It rejects symlinks and group- or world-writable leaf directories.
The runtime needs `df -Pk`. An unreadable capacity probe denies admission.

Each node counts the two directories together when they share a filesystem
device. Different devices each get the configured byte limit. The default
limit is 8 GiB and the minimum free space is 256 MiB. At most 1,024 files
can be reserved per device. The node checks both conditions before creating
a stage or publishing a Browser reservation.

- The new declaration plus all outstanding declarations fits in the byte limit.
- Available bytes cover the free-space floor, the new declaration and only
  the **unwritten** portion of outstanding reservations.

The worker rechecks on subsequent writes after one second or at the next
chunk beyond a 4 MiB window. It receives sizes and paths only. Writes remain
in the producer. Filesystem quotas cover external writes, allocation overhead
and races between probes. When nodes share a volume, assign separate directories
and hard quotas. Keep the sum of node budgets below the volume's usable space.
Never mount one staging directory in multiple running nodes.

A private zero-length marker stores the file UUID, byte limit and expiry.
The startup scan reconciles marked files, keeps active reservations and removes
abandoned transient files. A transfer can pin its file through cancellation.
Failed unlinks remain charged and are retried on a 30-second sweep. Do not
remove markers manually. Drain in-flight Browser uploads before upgrading.
Older unmarked reservations cannot be finalized and must be requested again.

`GSMLG.Storage.UploadDisk.stats/0` reports reserved and written bytes, file
count and oldest age per device, plus rejected admissions since worker startup.
The worker emits `[:gsmlg, :storage, :upload_disk]` for occupied devices every
30 seconds and `[:gsmlg, :storage, :upload_disk, :rejected]` on denial.
Enforce per-client request limits at the proxy as appropriate.

### Image processing

Variant generation streams the original to a separate temporary file and
verifies the recorded digest when present. The automatic raster path skips
SVG, objects over 64 MiB, multi-page inputs, dimensions above 16,384, images
over 24 million pixels, and unsupported band layouts. It accepts one to four
unsigned 8- or 16-bit bands. Outputs are limited to 4,096 pixels per dimension.
These checks affect derived images only. They do not remove the original.
Keep a separate memory budget for native libvips allocations.

## Historical transfer check with fixed 5 MiB parts

A Linux loopback run used the locked S3 SDK and a streaming HTTP test server.
Each row used a fresh BEAM with a sparse file containing a distinct marker
per part. The server checked Content-MD5 and signed SHA-256 per part, verified
ETag order in the completion request and compared the whole-file SHA-256
against an independent read. The sink discarded bytes after validation.

| File | Parts | Elapsed incl. preflight | MiB/s | Sampled BEAM binary peak | VM RSS start → peak |
| --- | ---: | ---: | ---: | ---: | ---: |
| 32 MiB | 7 | 1.64 s | 19.53 | 2.87 MiB | 97.06 → 105.40 MiB |
| 512 MiB | 103 | 39.03 s | 13.12 | 2.88 MiB | 98.63 → 101.04 MiB |
| 5 GiB | 1,024 | 397.02 s | 12.90 | 3.31 MiB | 101.50 → 102.34 MiB |

This measures a single SDK upload in a shared test environment. Browser
transport, durable production S3 readback, concurrent capacity and native
image decoding require separate measurements. Regression tests cover
out-of-bounds and truncated sources, digest changes, multipart failure,
admission, thumbnail limits, and small-object readback.

## Embedded ESS acceptance

Run `scripts/test/storage_uploads.exs` in a fresh test VM using an empty
PostgreSQL database named `storage_acceptance`. See its header for the command.
The script creates a temporary ESS root and test buckets, and uses a
two-connection pool. It covers signed writes and streamed SHA-256 readback,
rejection before enumeration, parallel slot admission, Browser restart and
duplicate finalization, and an independent knowledge backup and restore.
The default largest object is 32 MiB. Set `STORAGE_LARGE_MIB=512` or
`STORAGE_LARGE_MIB=5120` only after provisioning enough **disk** for staged
bytes, all multipart data and the assembled object.

The earlier six-test suite passed on a loopback run with PostgreSQL 16.2,
ESS and SDK 0.10.11, Concord 3.3.1 and Gaoxy 0.16.10. The isolated run used
a 2 GiB Gaoxy capacity model and a temporary memory-backed test mount.
The 5 MiB minus one byte, 5 MiB, 5 MiB plus one byte and 32 MiB round trips
took 761, 567, 664 and 3,549 ms respectively. Sampled whole-VM RSS including
ESS and the client peaked at 141.5 MiB. The ESS and upload directory peaked
at 106.3 MiB and was empty after teardown. The larger SDK measurements above
use a different sink and do not measure a durable 5 GiB round trip.

## Current transfer checks

See [load test](upload-load.md) for concurrent writes, readback and recovery.
For a source-only 5 GiB check on a filesystem that supports sparse files,
run the following command. It reads the entire file twice and checks every
part boundary, the chunk size and the overall digest. It does not write
an S3 object.

```sh
STORAGE_UPLOAD_SCALE=1 mix test apps/gsmlg_storage/test/gsmlg/storage/upload_source_test.exs
```
