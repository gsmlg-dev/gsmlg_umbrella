# Storage upload load test

Run [the acceptance script](../../scripts/test/storage_uploads.exs) from the
repository root in a fresh Linux test VM. It starts a loopback ESS listener
with generated credentials. Point the test database settings at an empty,
disposable local PostgreSQL database named `storage_acceptance`. Unset
`DATABASE_URL`, `PGHOST` and `MIX_TEST_PARTITION` if inherited from another
environment. Use the test role's `POSTGRES_USER`, `POSTGRES_PASSWORD` and
`POSTGRES_PORT` as needed.

Give `TMPDIR` and `PLUG_TMPDIR` the same private, quota-controlled disk
directory. Allow at least 1 GiB free for the four-writer run. The following
example assumes the database and directory have been provisioned.

```sh
export MIX_ENV=test SKIP_SANDBOX_POOL=true POSTGRES_DB=storage_acceptance
export POSTGRES_HOST=127.0.0.1 TMPDIR=/srv/gsmlg/upload-test
export PLUG_TMPDIR="$TMPDIR"
STORAGE_LOAD=1 mix run --no-start scripts/test/storage_uploads.exs
```

## Conditional read recovery

Set `STORAGE_LOAD=1 STORAGE_READERS=4` to run four 32 MiB writers followed
by four concurrent signed readers. A closed upstream connection can trigger
up to two conditional GETs per reader. Count
`[:gsmlg, :storage, :read_resume]` events to distinguish an uninterrupted
read from a recovered one. The event reports `count` and `delay_ms`.
Each reader must finish with the original digest. A separate test checks
that ESS returns 206 for a matching ETag and 412 for the same condition
after a same-length replacement.

On the isolated one-scheduler VM described below, three consecutive runs
verified all 12 objects with eight conditional GETs. A fourth run stopped
during publication with `:outcome_indeterminate`. The writer did not
replay the ambiguous operation. Gaoxy 0.16.10 has a 50 ms admission
deadline, so a long scheduler stall can still interrupt a request.

With two schedulers, all eight checks passed in 16.5 s. The four-writer
run published at 31.44 MiB/s with p50 of 3,971 ms and p95 of 4,070 ms.
All four reads matched, the six excess writers were rejected, and teardown
left the test mount empty. Peak sampled RSS was 166.4 MiB for this run.

## Earlier loopback results

The isolated Linux run used precompiled project modules, PostgreSQL 16.2
with a two-connection pool, ESS and SDK 0.10.11, Concord 3.3.1 and Gaoxy
0.16.10. The BEAM ran one scheduler. The VM had no cgroup mount, so the
Gaoxy capacity probe used a 2 GiB model. The temporary test root was
memory-backed. File pages therefore consumed host memory in addition to
the reported BEAM RSS. The current ESS host uses a 256 KiB HTTP buffer
and a 64 KiB default read chunk.

| Scenario | Result | Peak RSS | Peak binaries | Peak test root |
| --- | --- | ---: | ---: | ---: |
| 32 MiB stream | 2.212 s round trip | 143.7 MiB | 3.57 MiB | 106.3 MiB |
| Four 32 MiB streams, then one reader at a time | 29.68 MiB/s aggregate publication | 139.4 MiB | 7.43 MiB | 461.1 MiB |
| 512 MiB sparse file in a separate VM | 17.360 s round trip | 139.8 MiB | 9.36 MiB | 563.3 MiB |

All seven tests passed in 11.6 s with `STORAGE_LOAD=1`. The four writers
reserved 128 MiB together, rejected six extra attempts before enumeration
and released all reservations and slots. Publication p50 was 4,285 ms
and p95 was 4,313 ms. All four streamed GETs matched their SHA-256 values.
The producer interruption and subsequent retry also passed.

These results cover **concurrent writes followed by sequential reads**.
With the previous host defaults, two and four simultaneous readers produced
interrupted GETs after successful publication. The logs showed Gaoxy
`budget_timeout` or `deadline_exceeded` and the SDK reported a closed
transport. The 64 KiB HTTP/1 setting reduces per-chunk admission work.
With this setting, the isolated four-writer, four-reader test passed
three consecutive runs with two BEAM schedulers. Publication throughput
ranged from 32.95 to 38.96 MiB/s. With one scheduler, two of three
isolated trials passed and one still hit the admission deadline.
These measurements predate conditional read recovery.

The 512 MiB run selected only the single-file test. All 40 parts reached
ESS, with a part size of 13,434,880 bytes and a shorter last part. The
catalog digest and the full streamed readback matched the source digest.
The sparse input reused interior part data. An earlier run with unique
parts was killed during assembly on the memory-backed mount. Earlier
attempts also saw HTTP 503 on `UploadPart` before bounded replay was enabled.
Both successful runs left zero bytes under the temporary mount. The
available space was insufficient for a 5 GiB ESS round trip.

A final run on the two-scheduler VM with `STORAGE_LOAD=1 STORAGE_READERS=4`
passed all seven checks in 11.3 s. All four objects matched on simultaneous
readback. Publication p50 and p95 were 2,785 ms and 2,977 ms, with aggregate
throughput of 43.0 MiB/s. This is a single loopback measurement.
The [5 GiB source-only check](streaming-uploads.md#current-transfer-checks)
read and verified all 40 parts at 128 MiB per part, in 64 KiB chunks.

## What to check

- Four transfers reserve 32 MiB each before the first write. Six additional
  requests must return `upload_busy` without consuming their enumerables.
  The barrier releases all four writers together. Every object must become
  active and match the expected size and SHA-256 in the catalog and through
  a signed, streamed GET. All slots and reservations must clear. A new upload
  must succeed.
- The producer interruption test kills the owner after 1 MiB of a declared
  5 MiB stream. Check that the stage and marker disappear, disk and slot
  counters return to zero, the bucket listing stays unchanged and a fresh
  upload succeeds. The test models process loss during staging. Browser
  network disconnects and a node crash during S3 multipart transfer require
  separate checks.
- Publication times start when the writers resume and end when
  `Storage.upload/4` returns. This excludes initial digest generation and GETs.
  With four samples, nearest-rank p50 is the second time and p95 the slowest.
  Aggregate throughput divides 128 MiB by the slowest time. The single-file
  timer includes source preparation, publication and readback.
- Sampling runs approximately every 150 ms. `rss_kib` covers the BEAM
  running the client, test harness and ESS. `binary_bytes` is the VM-wide
  binary allocation. `root_kib` samples `du -sk` over the whole test root,
  including previous objects, multipart data, staging and metadata. Peaks
  can miss brief spikes. PostgreSQL runs separately.

## Larger files and simultaneous reads

The [Storage acceptance workflow](../../.github/workflows/storage-acceptance.yml)
runs the 5 GiB non-sparse case on a disk-backed GitHub runner. Start it
from Actions using **Run workflow**. It also runs when its workflow file
changes on main. The job checks disk space, the test result, transfer size,
part size and cleanup. The `storage` log lines report elapsed time and
sampled resource peaks.

Use a fresh VM and a dedicated disk with room for the staged input, all
parts, the assembled object, other test data and the free-space floor.
For 5 GiB provision at least 20 GiB free and verify the filesystem quota
and the upload limits before starting. Avoid tmpfs for this run.

```sh
STORAGE_LOAD=single STORAGE_LARGE_MIB=5120 mix run --no-start scripts/test/storage_uploads.exs
```

`STORAGE_LOAD=single` runs only the largest requested round trip, with
sampling. `STORAGE_LARGE_MIB` accepts 128, 512 or 5120. Without it the
largest file is 32 MiB. By default the script generates a lazy 64 KiB
stream and exercises staging.

For a separate check using a sparse file, run the following command.

```sh
STORAGE_LOAD=single STORAGE_LARGE_MIB=512 STORAGE_SPARSE=1 mix run --no-start scripts/test/storage_uploads.exs
```

`STORAGE_SPARSE=1` uses the file path API for single transfers of 32 MiB or
more. The first and last parts have distinct markers. Interior parts alternate
between two markers, allowing LocalCAS to reuse identical part blobs. Every
byte still goes through the signed PUT and streamed GET. This mode bypasses
one-shot staging and underestimates disk consumption for unique data.
The concurrent writers always use lazy streams.

`STORAGE_READERS` controls the separate readback phase after all four
uploads finish. The default is one. Set it to 2, 3 or 4 to exercise
concurrent GETs. The script fails if a read cannot recover or the digest
does not match.

## Multipart completion regression

With the former fixed 5 MiB parts, a 512 MiB sparse source reached
103 successful part uploads. Embedded ESS 0.10.11 then returned HTTP 500
from `CompleteMultipartUpload`. A local trace recorded
`{:invalid_txn, :too_many_success_ops}` in the S3 error handler.

In the standalone data path, ESS commits the object head and marks the
upload complete before clearing part metadata. The first cleanup page
can contain 100 parts. Each part causes two metadata deletes plus a radix
leaf removal. For a complete set of 2 to 100 sequential parts the tree
root, upload descriptor and bucket descriptor add three operations.
Concord 3.3.1 limits a transaction to 128 success operations. A 42-part
cleanup already needs 129. The application therefore targets at most
40 parts while keeping reads at 64 KiB.

A completion error can arrive after object publication. Check the object
key and processing manifest during incident recovery. The normal storage
upload path attempts to delete its own payload and marks the manifest
deleted for cleanup. Aborting a completed multipart upload cannot remove
the published object.
