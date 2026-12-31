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

## HTTP/1 transfer budgets and timeouts

The embedded host now defaults to a 512 KiB HTTP buffer and a maximum
64 KiB native read. Explicit ESS limits still take precedence. Gaoxy
reserves four receive buffers per active H1 request, so the larger default
charges an additional 1 MiB per active request against the existing limit.
The upload source still yields up to 64 KiB at a time.

Gaoxy 0.16.11 lets a request reuse settled credit for
successive 1 MiB fixed-length Plug reads, including the final copy. A local
gate check verifies the owner, active request and allocation before reuse.
Underfunded reads use normal admission. Funded file responses keep their
write deadline across the gate and socket. New budget requests still have
a 50 ms deadline. In 0.16.12 the first H1 header fragment is accounted
for once. Empty responses avoid an extra send and fixed response bodies
can reuse settled credit. A late reservation retains its cleanup receipt
even if the first release times out. The umbrella locks `gaoxy`, `gaoxy_http`
and the `gaoxy_websock_adapter` package at 0.16.12. The storage host and
both Phoenix apps require at least that version of `gaoxy_http`.

A control using a signed 12 MiB part paused the receiving socket after
4 MiB, then accepted a retry of the same part. With a 60 s write idle
limit the request timed out at 60.002 s and the part finished at 61.022 s.
With a 5 s limit the blocked write timed out at 5.361 s and the retry
finished at 5.966 s. A continuously progressing transfer (6.942 s) and a
delayed response (6.788 s) both succeeded on their first attempt. This
experiment separates a stalled send from time spent waiting for a response.

In a separate loopback run, Gaoxy reported budget timeouts and expired
admission deadlines alongside ten HTTP 503 responses and two closed
part requests. All 40 parts were eventually accepted, but ESS was still
assembling the object at the former 60 s completion deadline. Two
subsequent 5 GiB sparse runs with the larger reserve and companion Gaoxy
changes completed assembly in 87.915 s and 91.013 s. Each used 40 signed
requests for 40 parts and passed streamed SHA-256 readback. The sparse
source permits CAS reuse and skips staging. Use the full disk-backed
workflow below for a comparison on a hosted runner.

An earlier paired run used Gaoxy `d32c6dde`, three BEAM schedulers and
a 2 GiB capacity model with PostgreSQL 16.2, ESS and SDK 0.10.11 and
Concord 3.3.1. A 5 GiB stream went through disk staging, upload, assembly
and full signed readback in 405.545 s. The local generator repeated two
interior part patterns while keeping the first and last distinct so CAS
could reuse blocks on a limited disk. All 40 parts of 128 MiB succeeded
on their first attempt. Part p50, p95 and maximum were 3.158 s, 4.676 s
and 5.759 s. Assembly took 91.261 s. The SHA-256 matched, cleanup left
no test roots and sampled BEAM RSS peaked at 141.8 MiB. The checked-in
workflow still uses unique data. Its timing is not directly comparable.

## Gaoxy 0.16.11 disk-backed acceptance

The 2026-12-31 loopback run loaded the published Hex packages, with
Elixir 1.18.4, OTP 28, three BEAM schedulers, PostgreSQL 16.2, ESS and SDK
0.10.11 and Concord 3.3.1. The isolated runner used precompiled modules
and a 2 GiB Gaoxy capacity model because it had no cgroup mount. Both
staging and ESS used a private ext4 directory. The 5 GiB source used the
checked-in 64 KiB generator with distinct offsets and no sparse file.

| Measurement | Result |
| --- | ---: |
| Signed parts | 40 × 128 MiB |
| HTTP attempts / failed attempts | 42 / 2 |
| Part p50 / p95 / maximum, including retries | 5.103 / 8.900 / 12.334 s |
| CompleteMultipartUpload | 132.947 s |
| Generation through signed SHA-256 readback | 600.528 s |
| Peak sampled BEAM RSS / binary allocation | 152.0 / 12.9 MiB |
| Peak sampled test root | 15.0 GiB |

Parts 9 and 13 each saw a closed connection on the first attempt and a
200 on the second. Gaoxy logged an admission budget timeout and an expired
deadline near those attempts. All parts completed in order. Completion
needed one request, and readback matched the expected length and digest
without a conditional resume. The test covers successful recovery while
admission deadlines remain observable. The earlier hosted run and this
local run use different machines and cannot isolate the version's effect
on latency. This run preceded the extra confirmation GET, conditional
manifest creation and part socket error changes.

A final 512 MiB non-sparse run exercised the revised creation path
with 40 parts and 40 requests for those parts. Assembly took 13.795 s.
The full round trip including staging and signed readback took 59.087 s.
The length and SHA-256 matched. Peak sampled RSS was 154.1 MiB and peak
binary allocation was 9.0 MiB. This smaller run did not repeat the 5 GiB
assembly timing.

## Concurrent publication latency

Use the same disposable database and private disk setup as above. Allow
at least 8 GiB free for this mode. It retains the signed objects and their
multipart data until the test root is removed at teardown.

```sh
STORAGE_LOAD=tail mix run --no-start scripts/test/storage_uploads.exs
```

Each of 25 rounds starts four 32 MiB streams with distinct content.
The writers hold all four transfer slots while the test checks that six
additional uploads are rejected before the first byte. After releasing
the writers together, the test measures each publication until
`Storage.upload/4` returns. This includes staging, verification, any part
retries, assembly and catalog updates. Initial test data hashing and
subsequent GETs are outside the publication timer.

Each round then reads the four objects concurrently by default. Use
`STORAGE_READERS` to select one to four readers. The test checks the
catalog record, length and streamed SHA-256 for every object. It checks
that slots and disk reservations return to zero and that a subsequent
1 MiB transfer succeeds.

The summary ranks all 100 publication times together in microseconds
before reporting nearest-rank p50, p95, p99 and maximum in milliseconds.
P99 is the second slowest observation in this run. HTTP attempt counts,
failed attempts, read resumes, write confirmations and Gaoxy rejection
events cover the 25 rounds. A request can emit more than one rejection
event. The 150 expected local slot rejections are separate. The test
reports failed SDK publications per round and withholds latency
percentiles if any publication fails.
The client, server and disk share one host, so these samples describe this
workload and cannot predict production percentiles.

### Gaoxy 0.16.12 integration diagnostics

An initial local trial using the 0.16.12 core and HTTP code verified
54 of 56 publications in the first 14 rounds. Two manifest writes had
indeterminate transport outcomes. A disconnected catalog GET stopped the
next round. A second trial stopped during payload readback in round five.
Neither trial produced latency percentiles. The first log recorded 404s
on the first confirmation reads, without the exact second error codes.
The second log recorded a closed stream without a resume event. Neither
log establishes that every disconnect came from the admission gate.

The recovery tests exercise an initial conditional PUT that loses its
response, a truncated ordinary catalog GET and a signed object GET closed
between headers and the first byte. The latter consumes one of the two
existing conditional retries. A continuation must make progress to earn
the next retry. Count `storage catalog_read_retry_ms` separately from
payload resumes.

### Gaoxy 0.16.11 results on 2026-12-31

The final loopback trial used three BEAM schedulers without CPU pinning
and the same 2 GiB capacity model as the disk-backed run. The eight
regular checks passed. In the separate 25-round run the four readers
verified all 100 objects and all 150 excess writers were rejected before
enumerating the stream. The follow-up 1 MiB transfer passed.

| Measurement | Result |
| --- | ---: |
| Publication p50 / p95 | 8.118 / 10.296 s |
| Publication p99 / maximum | 11.475 / 11.752 s |
| Signed parts / HTTP attempts | 700 / 706 |
| Failed first attempts | 3 HTTP 503, 1 HTTP 500, 2 closed connections |
| Read resumes / write confirmations | 0 / 0 |
| Peak sampled BEAM RSS / binary allocation | 319.6 / 27.3 MiB |
| Peak sampled test root | 6.39 GiB |

All six affected parts recovered on their second attempt. There were
16 Gaoxy rejection events, including 10 expired deadlines, five budget
timeouts and one pending decision. The 50 ms admission limit remained
in effect. This trial exercised part recovery. The conditional manifest
recovery and socket `:einval` paths were checked separately with injected
failures. The run does not establish a production failure rate or an
improvement over the earlier incomplete trials.

### Gaoxy 0.16.11 diagnostic runs

The first two trials stopped on an error in rounds 2 and 6. The test now
counts SDK publication errors across all 25 rounds before failing. Two
subsequent trials ran with three BEAM schedulers on four pinned vCPUs in
the shared VM. The first verified 99 of 100 uploads. Multipart completion
was unconfirmed in round 22. After adding the second confirmation GET,
97 of 100 verified. One manifest creation returned 503 and could not be
confirmed. The other failures were a transport `:einval` and an unknown
transport outcome. Two separate manifest writes recovered by readback.
Neither trial qualified for publication percentiles.

In the eight-check suite the pinned runs each failed one check. Three
unrestricted runs of that suite with three BEAM schedulers then passed
all 24 checks, including a recovered manifest. Those runs preceded
conditional manifest creation and part socket error handling. Scheduling
and host contention vary between trials. The differences cannot be
attributed to any one change.

## Earlier loopback results

The isolated Linux run used precompiled project modules, PostgreSQL 16.2
with a two-connection pool, ESS and SDK 0.10.11, Concord 3.3.1 and Gaoxy
0.16.10. The BEAM ran one scheduler. The VM had no cgroup mount, so the
Gaoxy capacity probe used a 2 GiB model. The temporary test root was
memory-backed. File pages therefore consumed host memory in addition to
the reported BEAM RSS. That run used a 256 KiB HTTP buffer and a 64 KiB
default read chunk.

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
part size and cleanup. The job reports total and failed HTTP attempts,
nearest-rank p50 and p95 over all 40 completed parts, maximum part latency
and sampled resource peaks. Part latency includes retries and SDK backoff.
After cleanup a fresh BEAM and ESS store run the concurrent test on the
same runner. It must verify 100 publications in 25 rounds, with 700
completed parts and 150 excess requests rejected before staging.

The default transport emits `[:gsmlg, :storage, :upload_part, :attempt]`
for each numbered part attempt, including transient failures followed by
success. The script prints the part number, attempt, HTTP status or transport
error, and duration. Match these lines to Gaoxy rejections, conditional GETs
and write confirmations. A write idle timeout identifies a stalled socket
write. A request timeout alone does not identify the stalled phase.

The [5 GiB run on Gaoxy 0.16.11](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/52969895839)
at `406714f` finished in 193.065 s. The 40 parts required 48 attempts.
Part p50, p95 and maximum were 1.310 s, 7.221 s and 13.911 s. Completion
took 36.310 s and the signed readback matched. The sampled BEAM RSS peaked
at 174,036 KiB. Current runs check both loaded Gaoxy versions against
`mix.lock` and reject a changed dependency resolution.

The [earlier 5 GiB run](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/52802634496)
at `3fece0f` finished in 869.725 s. Of the 40 parts, 28 took 1.213–1.482 s
and 12 took 61.503–62.410 s. That job recorded only the final result of each
part, so the specific cause of each retry is unknown.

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

A completion error can arrive after object publication. For managed uploads
the writer [checks the object's bytes](streaming-uploads.md#ambiguous-writes)
before deciding whether the new object can be published in the catalog.
Aborting a completed multipart upload cannot remove the published object.
