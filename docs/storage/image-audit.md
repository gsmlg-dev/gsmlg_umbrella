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
