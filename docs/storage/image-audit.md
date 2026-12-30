# Read-only audit of managed image originals

Older thumbnail generation could overwrite an original when its key ended in
a dot. The audit checks active images under the `.gsmlg-storage/objects/`
manifest prefix. It issues only ListObjectsV2, HEAD and GET. It never starts
the umbrella, its cleanup worker or the database. No storage configuration is
loaded from the admin database.

## Running an audit

Use a dedicated read-only identity with ListBucket on the manifest prefix and
GetObject on the manifests and managed images. Supply `AWS_ACCESS_KEY_ID`
and `AWS_SECRET_ACCESS_KEY` through the process environment. Pass the endpoint
and bucket explicitly. Run from the umbrella root with dependencies installed.

```sh
mix storage.audit_images --endpoint https://s3.example.org --bucket images \
  --region us-east-1 --page-size 100 --pause-ms 50 --max-pages 1
```

The default page size is 100 (maximum 1,000). The task processes one entry at
a time and waits 50 ms before each entry by default. Omit `--max-pages` to
continue through the entire listing. Add `--verify-all` to stream every active
image that has a checksum. This detects equal-length corruption even when the
metadata looks normal. It can significantly increase read traffic.

Read the JSON lines in standard output. A `finding` contains the SHA-256 of
the exact UTF-8 manifest key as `ref`, the result and evidence codes. To
correlate with a known file, hash `.gsmlg-storage/objects/<uuid>.json`
without a newline. Keep the report private. A `page` carries cumulative
counts for the current invocation and a `resume` value. Only a null cursor
means the listing is complete. A successful command can still have findings.

Pass a non-null cursor to `--resume` using the same credentials, endpoint,
region, bucket and verification mode. The cursor protects the provider's
continuation token. A failed listing exits with an error. After an interruption
restart at the last completed page and deduplicate partial findings by ref.
Start over if the service expires the cursor or the backend changes. Scans
are not point-in-time snapshots, so reconfirm findings before recovery.

Keep each invocation's output in a separate private file. If the process died
mid-line, discard that incomplete JSON line. Use the last complete `page` as
the checkpoint and add only that page's cumulative counts to the final
counts of the next invocation. Do not sum every page. If no page completed,
restart that invocation with the same input cursor. Compare repeat findings
by `ref` and keep one copy of identical observations. Recheck conflicting
observations against the live manifest before drawing a conclusion.

## Interpreting results

| Result | Meaning |
| --- | --- |
| `skipped` | Inactive manifest or non-image. |
| `screened` | No metadata warning. The bytes were not hashed. |
| `verified` | The original matched its manifest digest and had no metadata warning. |
| `risk` | A shared key, absent extension, trailing dot, length or MIME discrepancy was found, but the bytes matched. |
| `damaged` | A complete streamed read disagreed with the saved SHA-256. This does not identify the cause. |
| `missing` | HEAD returned 404. Check permissions and the current object version. |
| `unknown` | No usable checksum, incomplete read, access failure or invalid manifest. Manifest reads are capped at 1 MiB. |

For missing or damaged originals, check object version history and independent
backups. The scanner does not establish their availability. Validate candidate
bytes against the saved checksum before planning a separate restore. Avoid
regenerating thumbnails until the original has been verified.

## Checking recovery candidates without a restore

1. Match the report `ref` to the exact manifest key, then reread the manifest.
   Confirm the identity, status, object key, size and trusted SHA-256. Stop
   if the target changed or there is no trusted digest.
2. For history checks, use a separate reader with `s3:ListBucketVersions`
   and `s3:GetObjectVersion`. Follow listing pagination, filter by exact key
   and exclude delete markers. Request a specific version ID and verify the
   response identifies that version. Enabling versioning after an incident
   cannot recover bytes that had already been overwritten.
3. When no historical copy matches, locate an independent backup using its
   own inventory. Stream either source in bounded chunks, counting bytes
   and updating SHA-256. Accept only a complete read matching both manifest
   values. Record the source version or backup snapshot and verification
   result privately. An ETag or matching size alone is insufficient.
4. Leave the object, manifest and variants untouched. A matching candidate
   still requires a separate restore decision and a fresh target check.

## Local acceptance drill

From the umbrella root with dependencies installed, use a fresh test VM.
The drill needs a writable temporary directory and a loopback listener. It
does not need a database, external credentials or an existing bucket.

```sh
MIX_ENV=test mix run --no-start scripts/test/storage_image_recovery.exs
```

The script starts a disposable ESS instance at `127.0.0.1` on an ephemeral
port. A setup identity creates a versioned bucket and six synthetic image
manifests. The drill uses a separate read-only identity after setup. It
removes the temporary data on test teardown.

The checks cover three two-entry pages. Default screening misses a same-size
overwrite that `--verify-all` detects. The full run has one each of
`verified`, `risk`, `damaged`, `missing`, `unknown` and `skipped`. The script
interrupts the scanner during page two, rejects the cursor in the wrong
verification mode, then resumes from page one's checkpoint. Five emitted
findings reduce to the same four unique findings as the uninterrupted scan.

Only the previous version of the overwritten object matches its manifest.
The missing object has no ESS history and matches a separate local backup
fixture outside the ESS data tree. Both checks stream bytes. The script
compares version listings before and after verification, and allows only GET
and HEAD in the ESS router trace. The printed GET count includes listings.
This drill tests byte integrity with synthetic data. It does not verify
production backup availability, image decoding or a live restore.
