# Bounded file uploads

## Data flow

LiveView sends 64 KiB chunks. Both storage and Gao Knowledge use the same
writer. It acknowledges each chunk after a successful local file write and
checks the declared length again at close. The upload channel owns the Plug
temporary file until consumption or termination. A cancelled or incomplete
upload is discarded.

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

A file up to 5 MiB uses a streamed PUT. Larger transfers send sequential 5 MiB
S3 parts, each produced in 64 KiB reads. Failed parts and completion errors
trigger a best-effort abort. Configure the bucket to expire incomplete multipart
uploads after a node crash. For ordinary admin uploads only the short manifest
publication step holds a database lock. Uploads with expired or changed intents
cannot become active.

Gao Knowledge retains its 32 MiB limit. Its disk-backed reader feeds the
existing create-only ESS operation with a pinned bucket generation. Browser
artifact PUTs keep their capability, content length, digest and expiry checks.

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

Set `PLUG_TMPDIR` to a private, quota-controlled directory on persistent
disk. Verify the mount and free space on each node. A memory-backed temporary
directory charges file pages to the container's memory budget. At the default
limits ten simultaneous 5 GiB files can occupy 50 GiB before consumption.
Reserve additional space for internal streams, variants and Browser upload
reservations. The reservation directory has its own `upload_reservation_dir`
setting. Enforce per-client admission at the proxy as appropriate.

Variant generation streams the original to a separate temporary file and
verifies the recorded digest when present. The automatic raster path skips
SVG, objects over 64 MiB, multi-page inputs, dimensions above 16,384, images
over 24 million pixels, and unsupported band layouts. It accepts one to four
unsigned 8- or 16-bit bands. Outputs are limited to 4,096 pixels per dimension.
These checks affect derived images only. They do not remove the original.
Keep a separate memory budget for native libvips allocations.

## Transfer check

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
