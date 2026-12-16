# Gao Knowledge repair

## Current local acceptance, 2026-12-16

The two missing attachments from the December 3 transfer are now present. With ESS 0.10.4, the development store accepted both verified local originals using create-only writes. A revision-checked update corrected the homepage. A complete ESS readback matched **3,849 distinct paths and 1,987,372,008 bytes**, including 1,817 note files, all 1,925 attachments, navigation and the source archives. The private ledger is `.devenv/state/gao-knowledge-transfer/verified-20261216.jsonl`. The updated `index.md` SHA-256 is `8c4584650d94b55d8235859d79563fdd6d58b5b5653589b5a880d90454dacdb4`. The earlier missing-file counts and [ESS #34](https://github.com/gsmlg-opt/ex_storage_service/issues/34) blocker below are historical.

The managed development process restarted with its original storage and database. The home and admin sign-in pages returned 200, an unauthenticated library request redirected to sign-in, and ESS reported ready. A subsequent scan completed without errors. PostgreSQL had 3,849 visible projections, two older test tombstones, 3,849 change records and no pending operations. The temporary browser account was removed. Storage cleanup stayed disabled.

### S3 backup and recovery

The [operator runbook](operator-runbook.md#s3-content-backup-and-restore) covers configuration, permissions, retention, listing, verification and restore. **Files → S3 backup** requires a dedicated configured destination and credentials. Both backup and verification report file progress independently of the browser connection. Restore is an operator command. The existing ZIP size and entry limits are unchanged.

| Exercise | Observed result |
| --- | --- |
| Full library | Exported an isolated copy through the signed loopback S3 service. Retrying after interruption reused verified blocks. Listed and verified the published manifest and restored 3,849 files to a new bundle. All sizes and hashes matched the local ledger. This first destination shared the test ESS content store. |
| Independent cold restore | Reopened the backup with read-only access. A separate runtime with new, empty ESS metadata and content storage used `backup-restore` under a different prefix. It created 3,849 files and reused zero. An independent streaming read of all 1,987,372,008 bytes matched the exact path set, every length and every SHA-256 in the transfer ledger. Restore and independent comparison took 1,110 seconds on this host. |
| Consistency and failure | Concurrent exports of identical content shared one block with separate manifests. A source write or deletion during copying stopped publication. A damaged block or manifest stopped verification. Restore rejected an extra file or different contents and resumed an exact subset by writing only the missing file. |
| Permissions | A prefix-scoped writer backed up both empty and populated libraries. A separate identity with only List and Get permissions verified and restored the files. Its attempt to publish new content returned HTTP 403 and left both earlier manifests intact. |
| Portable data | Round-tripped a multi-block binary, an empty file, Unicode and percent characters, reserved Markdown and its supporting directory, exact document bytes, MIME type, user metadata, cache headers and tags. Hidden paths and keys outside the bundle prefix stayed out. |

These checks used private local test buckets. There was no export to an external provider, production change, deletion of the populated source tables or deployment. The snapshots cover current visible files. Prior versions, IAM, database state and service configuration require their own recovery plan. Test snapshots are disposable.

### Workspace and sync

| Area | Verified behavior |
| --- | --- |
| Documents | Chromium opened the entire 1,246,074-byte migrated document in the Markdown editor. In an isolated library it saved an edit at the end of a long document, preserved YAML and all 12,001 CRLF sequences, and saved a plain-text edit. Same-page and cross-page heading links scrolled to the intended headings, including Chinese text. The full editor limit is 4 MiB. |
| Drafts and search | New and edited documents retained unsaved fields across navigation in the same tab. Successful saves cleared the draft. Search reported 351 matches for `Linux`, supported 50 and 100 results per page and opened the next page. Type, tag and imported label filters passed. |
| Files | Verified desktop and 390 px layouts, selection, batch copy and delete, rename, drag to a folder or parent with confirmation, and restoration as a new retained version after explicit test-bucket versioning. The original development bucket retained its settings. Directory pages reuse a bounded index for the current ESS revision. Cold or invalidated directories still require a listing. |
| Download | Chromium downloaded the 179,696,152-byte attachment and matched its SHA-256. Integration tests covered partial requests, changed ETags, empty files and unsatisfiable ranges. Ordinary browser uploads retain their 32 MiB limit. |
| [Offline sync](sync.md) | Two separate local replicas with distinct admin and S3 identities converged through initial pagination, offline edits, retry, conflict and delete. A committed ESS operation whose PostgreSQL completion was lost appeared before a subsequent same-key commit, even when its receipt was recovered last. |

### Regression results

- The final umbrella run with an isolated PostgreSQL database and signed S3 endpoint reported 1,962 tests, 13 properties, 30 exclusions and zero failures. An earlier run hit a timing failure in the unrelated proxy rules store. The same seeded case and the full rerun passed without changes to that app.
- Separately enabled the admin integration cases. All 38 LiveView, MCP and sync controller tests passed. The real ESS/S3 suite passed 14 tests, the directory suite passed 4, and the PostgreSQL and ESS flow suite passed 25.
- All 5 migration scenarios passed using disposable databases, including the sync migration after retirement, rerun and preservation of Knowledge state through the explicitly selected purge fixture.
- The admin asset build and all 77 JavaScript tests passed. Strict compilation, formatting, Credo and whitespace checks passed.

## Local successor workspace and data transfer, 2026-12-03

The admin workspace at `/gao_knowledge` opens the library index when available. It supports folder navigation, search by title, path or text, a Markdown reader, revision-checked editing, new documents, uploads and downloads. An empty writable library opens a new-document form. The development library uses its own persistent ESS store. The GaoNote runtime, routes, sidebar pages, MCP keys and sync transport have been retired.

### Transfer from the local development database

| Source | Destination and verification |
| --- | --- |
| 1,817 notes | 1,816 live and 1 deleted note were written as individual Markdown files. IDs and deletion metadata were retained. All 1,817 files were read back from ESS and compared with the prepared SHA-256 values. |
| 1,925 attachment records | All originals were read from the configured S3 source and checked against their manifests, totaling 1,964,562,049 bytes. 1,923 were written to their supporting directories and verified by readback. Two paths, totaling 287,511 bytes, remain pending. |
| 7,247 label associations, 20 label settings, one category setting and 2,061 audit records | The source archive contains the exact source records, original Markdown and attachment manifests. A separate storage archive preserves the two additional local catalog entries and available original/variant objects. Both archives were read back from ESS. |
| Navigation and references | An index and paginated catalogs provide browsing by title, label and trash status. The conversion rewrote 1,878 source references and encoded the names of 30 files containing `*`. The staged navigation had zero broken links. Source Markdown also contained 43 unresolved paths and 8 invalid references, recorded separately from the two blocked publications. |

The local acceptance manifest contains 3,849 paths. ESS returned matching bytes and SHA-256 for 3,847 distinct paths, including every note, all generated navigation and both archives. The source database still contains the notes, attachment records and operational history. The standard schema upgrade preserves a populated source. The separately invoked destructive migration remains pending until the outstanding files have been verified. The external S3 bucket was used for reads only.

After readback, a revision-checked edit updated the library homepage with the actual attachment count and the two pending files. The original transfer plan records the earlier homepage hash. The final readback ledger records the updated `index.md` SHA-256 as `a90f986bf038977130d6e408c860579ffbd1cef271e1fb13706d81350b70e5f2`.

**Historical ESS limitation, resolved December 16.** Two distinct file keys required more than Concord's 64 comparisons when ESS published its current-key and version indexes. Reproduction with short synthetic keys confirmed that the limit depended on the shape of the key index. The local transfer directory at `.devenv/state/gao-knowledge-transfer/` retained the verified bytes, checksums, intended paths and completed-file manifest for recovery after [ESS issue 34](https://github.com/gsmlg-opt/ex_storage_service/issues/34) was resolved.

### Local preview and browser acceptance

The managed dev server recovered the imported store after a cold restart. The database remained on the project's Unix socket. Both Phoenix endpoints answered on ports 4110 and 4111, and the ESS readiness endpoint on loopback port 9030 reported ready for metadata and data. The store retained its original key and Erlang identity. The startup now allows up to 120 seconds for Concord recovery before checking the filesystem namespace. The imported store was created under `nonode@nohost` and runs in standalone mode; distributed-node controls are disabled for this store. New named development stores retain peer connections and hold their identity stable while mounted. The local override in the ignored `devenv.local.nix` disables external storage cleanup for future `devenv up` runs in this checkout. Startup verified that the cleanup worker was absent.

A Chromium session signed in through the normal admin form, opened the Chinese homepage, followed the label catalog and opened a migrated note. From its supporting directory the browser downloaded an original attachment and matched its SHA-256 to the transfer ledger. It then created a Markdown document, saved a revision, found a unique phrase present only in the edited body, uploaded a text file, checked its preview, downloaded and compared its bytes, and deleted both temporary files. A 390 px mobile viewport showed the library without horizontal overflow and allowed opening and closing the directory browser and starting a new document. Visual inspection led to removal of a duplicate homepage title and improved link contrast. Earlier browser runs encountered intermittent waits for LiveView to connect during full navigation; the cause was not established. The subsequent desktop and mobile run completed.

After browser cleanup, the normal reconciliation pass left 3,847 visible projections and two tombstones for the test files. The temporary account and its three tokens were removed. An unauthenticated request to the Knowledge workspace redirected to sign-in, and the retired public note and MCP routes returned HTTP 404. [Local Knowledge preview](http://localhost:4111/gao_knowledge)

### Verification

- The real ESS/S3 contract passed 11 tests and the storage-to-PostgreSQL flow passed 7. The external-tag LiveView and MCP suites passed 11 tests, including create, rendered Markdown links, stale edits, search, uploads, downloads and non-cascading deletion. The populated/empty upgrade and later manual purge regression passed 5 tests against isolated PostgreSQL instances.
- Both strict compilation modes, formatter, Credo and 74 JavaScript tests passed. The isolated storage suite passed 194 tests. One combined admin test run reported native Gaoxy resource-budget setup failures, and one separate admin run received an unrelated proxy persistence broadcast. A fresh admin run reported 306 tests, zero failures and 11 external tests excluded. The storage UI file passed 28 tests and the isolated proxy bridge passed 9.
- The final UI and node changes passed strict test/dev compilation, formatting and Credo. The final signed-fixture admin LiveView/MCP run passed 11 tests. The node and controller/channel suites passed 18 tests, with a further 5 authenticated controller tests on an actual unnamed node. Seven development-runner cases and separate named and standalone runtime probes passed. `mix deps.unlock --check-unused` passed.


Task `GAO-KNOWLEDGE-REPAIR-001`.

## Source and delivery

The umbrella started from clean `main` at `bb297ba8366cf25f826cdcce035486955e211f43`. ESS upstream `main` and the umbrella's published pin both resolved to `e041054ad2c8be4d40d990d258e6449d353ba050`. Initial qualification used working trees over those bases. The separate, normal ESS checkout is `/home/gao/Workspace/gsmlg-opt/ex_storage_service-repair`. Its changed-file SHA-256 fingerprint is `e1ebd74aa8f7357f27aa762bdf9ea51dc2dee64c793aa7dbb9ca877db421e9d8`. This hashes the concatenation of each sorted repository-relative path, a NUL byte and the raw SHA-256 digest of the file. The umbrella includes an additive PostgreSQL migration for projection format versioning and the explicit `namespace_policy = "dedicated-bucket"` opt-in. Package versions and ecosystem lockfiles retain their baseline values.

ESS published the reviewed changes to `main` at `c35da38a467bbc8c18aa4d722f67c5968ce11a22`. The umbrella now pins that commit in `ess-source.lock`. [ESS source revision](https://github.com/gsmlg-opt/ex_storage_service/commit/c35da38a467bbc8c18aa4d722f67c5968ce11a22) · [ESS tracking issue #31](https://github.com/gsmlg-opt/ex_storage_service/issues/31)

The umbrella implementation and published pin are recorded at `6d7505716c5de8bb3604c9301d2e604905a12ad1`. The 2026-12-02 revalidation used `main` and `origin/main` at `413fe7b5e3030e9b522cf09a9635c429302bf019`, plus the two local migration regression updates listed below. The ESS source remained clean at the published pin. The user-supplied repair specification is named `gao-knowledge-repair-prompt.md` in this checkout.

The umbrella pre-publication changed-file fingerprint, using the same method and excluding this report, was `40668c6c5b81e51684e716592f8a557e41b7e3b933ccbfe9cd07fd29e5dd585d`.

### Pre-publication review build

The following setup qualified the source before an upstream commit was available. Use the normal `bash scripts/bootstrap_ess.sh` command for the published pin.

Create a disposable copy of the umbrella source and overlay the local repair, including the new migration and Frontmatter module. In that copy only, set the ESS dependency path in `apps/gsmlg_storage/mix.exs` to the absolute `apps` directory in the separate ESS review checkout. Leave the original Mix files, pinned `.ess-source`, lockfile and bootstrap script intact. The normal bootstrap continues to require the verified remote revision in `ess-source.lock`.

```bash
review_source=$(mktemp -d)
git archive HEAD | tar -x -C "$review_source"
git diff --binary HEAD | (cd "$review_source" && git apply)
git ls-files --others --exclude-standard -z | while IFS= read -r -d '' path; do
  cp --parents -- "$path" "$review_source"
done
# In the disposable mix.exs, point the two ESS path dependencies at the
# reviewed ESS checkout. Use ordinary Mix deps, npm and build commands there.
```

Use the project's locked devenv profile. For this run it supplied Elixir 1.18.5, OTP 28.4.0.6, Node 26.13.0, Rust 1.99.0 and PostgreSQL 16.15. Verification used isolated build paths and a disposable PostgreSQL cluster on a private Unix socket, with separate ESS roots and loopback listeners. The isolated dependency and build directories were seeded from previously compiled packages and the changed ESS core, ESS S3 and umbrella sources were recompiled. The migration rehearsal starts and migrates its own PostgreSQL cluster.

## Findings and fixes

| Cases | Original failure | Repair |
| --- | --- | --- |
| R01–R03 | `Path.supporting_directory/1` handled only ordinary Markdown. | Remove the final `.md` from raw valid visible paths, including reserved files. Keep extensionless assets and exact keys. Verify that deleting `index.md` preserves `index/`, its bytes and references from other files. |
| R04–R11 | A host-only check could never fence signed writes. Flat ESS keys could contain both visible files and their descendants. A signed race also exposed request-owned ETS allocation in the existing rate limiter. | ESS checks and updates the visible namespace with the object-head transaction. Explicit activation validates occupied keys and reserves bundle-prefix directories. Startup proceeds after a conflict only when the required reservations are durably pending. The limiter table now has a supervised owner. A definitive namespace rejection releases a multipart completion claim. |
| R12 | The plan grouped identical target strings and probed only exact occupied keys. | The planner uses the portable archive path validator for generated catalog, note and attachment paths. The real target adapter preflights raw planned keys against occupied bucket keys, including bundle-prefix ancestors. Verification also validates the resulting namespace. |
| R13–R15 | The conversion rewrote only the body and used that same incomplete view for deleted-owner attachment discovery. | Inventory the defined OKF fields alongside body links. Formata supplies scalar positions, then a semantic reparse confirms the intended change. Unsafe conversions report the specific field and target. Journal items retain original bytes and record replacements. Known missing attachments block the plan. |
| R16–R17 | A bare-destination regex stopped at the first parenthesis. | Locate complete destinations using parsed link spans and the Markdown form of each destination. Check balanced and escaped parentheses, angles, wrapped/container definitions, titles, URI encoding and literal percent. Run the original semantic verification on the rewritten document. |
| R18–R20 | Scans stored unresolved links without inventory; the reader probed only exact file rows. Bare extensionless metadata was dropped while dotted SPDX identifiers were considered paths. | Resolve against batched exact and descendant witnesses for the active bundle/backend/generation. Distinguish unresolved absence during incomplete scans. Re-project prior-format rows on a normal scan even when their revision is unchanged. Resolve ambiguous bare license/source values through inventory and preserve descriptors. |
| R21–R22 | The existing migration fixture did not combine these cases with portable round trip and replay. | Rehearse the real quiesced migration, then export and reimport into a separate S3 bucket. Exercise existing receipt, conditional edit, projection rebuild, legacy writer fence and two-tool paths. |

## Namespace and concurrency

The policy is scoped to a dedicated bucket. A bundle still maps to the original prefix, so `docs/manual.md` remains the raw S3 key for bundle-relative `manual.md` in a `docs/` bundle. Its reserved directories include `docs` even in an empty bucket. Stem directories are independent of reserved Markdown classification. File deletion leaves siblings and descendants at compatible paths untouched.

The durable Concord policy record is compared by revision at publication. Visible transitions read under a stable bucket revision and include a compare and touch of that bucket record in the same metadata transaction. Activation also compares and touches the bucket revision, including a compare against absence when a bucket is predeclared. If an independent writer wins, the other write recomputes against the newer revision. This covers signed PUT, COPY destination, multipart completion, host ObjectService writes and changes that make a retained version visible. A rejected multipart completion leaves a recoverable upload and no visible object. A historical head with the ESS replacement shape remains readable through the umbrella's revision adapter.

Existing conflicts leave the durable policy pending. The listener continues authorized reads and deletion operations that do not publish a visible head. It rejects attempts to publish until validation succeeds. The operator commands report status and the exact conflicts. No remediation mutates objects automatically. Policy and reserved roots survive restarts and bucket recreation. Raw `/` directory markers are rejected for both empty and nonempty payloads. Exact stored spelling is preserved, and archive-style case folding and NFC are used only to detect collisions. Link resolution remains case-sensitive.

Portable validation scans the opted-in bucket's head records on visible publication. Its cost grows with bucket inventory. Ordinary buckets keep flat-key semantics and skip that scan. These checks remain in ESS and use no PostgreSQL namespace lock.

## Validation

### Current published pin and working diff

The normal bootstrap verified the ESS pin. The source was compared with the checkout, and the current test changes were copied into the disposable validation directory. The build used the locked devenv profile with Elixir 1.18.5, OTP 28, Node 26.13.0, Rust 1.99.0 and PostgreSQL 16.15. Signed integration used real HTTP listeners on loopback and separate ESS metadata and blob roots. PostgreSQL used a newly initialized cluster on a private Unix socket. The migration script provisioned its own cluster.

| Command | Result |
| --- | --- |
| `bash scripts/bootstrap_ess.sh` | Verified the clean immutable ESS revision `c35da38a467bbc8c18aa4d722f67c5968ce11a22`. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_ess.exs` | 11 passed. The signed contract exercises both directions of the conflict on PUT, COPY and multipart completion. Each of the 16 ancestor/descendant races yielded one winning head, a missing losing head and a listing with only the winner. Policy activation, restart, bucket recreation, version restoration, marker handling and ordinary flat buckets passed. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile /tmp/gao-knowledge-revalidate.7DY7ol/signed-stress.exs` | 11 passed in 223.4 seconds. The disposable copy changed only the race loop to 64 iterations and the ExUnit timeout to 300 seconds. Each race asserted the winner bytes, loser absence and listing. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix ecto.create --no-compile` and `mix ecto.migrate --no-compile` with the same environment | Passed in the disposable database, through projection version migration `20261201000400`. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_flow.exs` | 7 passed. Signed S3 writes converged into PostgreSQL projections. Archive, Admin upload and copy conflict checks, conditional writes, receipt recovery and rebuild passed. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_migration.exs` | 1 passed. An occupied target ancestor and a missing file referenced only from live frontmatter produced blocking diagnostics. The new freeze assertion rejected `index.md` with `index.md/foo.md`, left the SQL fence in place with no run ID, and verified the target listing was empty. The corrected plan copied six objects, replayed copy and cutover, and exported and reimported the six exact paths and bytes. Reserved classification, rewritten links and rebuild were verified. |
| `MIX_ENV=test elixir --name gao_knowledge_verify_ui@127.0.0.1 -S mix test --no-compile --include external apps/gsmlg_admin_web/test/gsmlg/admin_web/controllers/gao_knowledge_mcp_controller_test.exs apps/gsmlg_admin_web/test/gsmlg/admin_web/live/gao_knowledge_live_test.exs` | 8 passed with a disposable TOML configuration. Verified reserved supporting directories and non-cascading deletion, the two-tool MCP contract, directory links, inventory-aware metadata, observed creation and deletion with the same source revision, and incomplete-scan behavior. |
| `MIX_ENV=test mix test apps/gsmlg_gao_knowledge/test apps/gsmlg_config/test/gsmlg/config/gao_knowledge_config_test.exs apps/gsmlg_web/test` | 56 knowledge, 3 configuration and 203 web tests passed. The two new planning cases assert a blocking diagnostic for the generated catalog plus curated descendant and for attachments with relative paths `./cover` and `./cover/image.png`. |
| `MIX_ENV=dev mix compile --warnings-as-errors`, `MIX_ENV=test mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict` and `git diff --check` | Passed. |

An initial focused invocation used `--no-start`, which left the Repo unavailable for four database tests. The normal test entry point started the Repo and passed all focused tests. Local command logs for this revalidation are under `/tmp/gao-knowledge-revalidate.7DY7ol/log`.

### Earlier implementation qualification

These results came from the pre-publication review build. Its authenticated Admin/MCP run enabled knowledge storage through TOML and applied the additive migrations to an isolated database.

| Command | Result |
| --- | --- |
| `bash scripts/bootstrap_ess.sh` in the source checkout | Passed for baseline ESS `e041054a`. Compiling the repaired umbrella with that historical pin emitted undefined-module warnings for the new filesystem namespace API. |
| `MIX_ENV=test mix deps.compile ex_storage_service ex_storage_service_s3` followed by `mix compile --warnings-as-errors` in the review source | Passed. Independent ESS core and S3 strict builds also compiled 135 and 33 files respectively. |
| ESS `mix test` against the metadata and focused S3 suites in isolated harnesses with the real Concord instance | 184 metadata and 9 S3 tests passed. The metadata race held both prepared transactions immediately before the real Concord compare, then verified exactly one live head and the resulting listing. S3 coverage included multipart recovery, concurrent limiter initialization, and HTTP/1.1 and HTTP/2 error framing. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_ess.exs` | 11 passed. Two independently signed clients raced 16 times, checking winner bytes, the missing loser head and the resulting listing. The suite also exercised both conflict directions, a multipart upload started before its conflict, version resurrection, both marker sizes, invalid host reservations, recreation, and an ESS plus Concord restart. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_flow.exs` | 7 passed. Verified signed writes, projection and operation durability, archive round trip, and the same occupied namespace conflict through an import, admin upload and admin copy. |
| `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_migration.exs` | 1 passed. The real preflight reported an occupied ancestor and missing bytes referenced only through live metadata. The rehearsal copied six objects, replayed copy and cutover, preserved the deleted owner's file and legacy identity mapping, exported and reimported equal bytes, then compared reserved classification and link projections on both bundles. Rebuild retained the migration mapping. |
| `MIX_ENV=test elixir --name gao_knowledge_repair_ui_final@127.0.0.1 -S mix test --no-compile --include external apps/gsmlg_admin_web/test/gsmlg/admin_web/controllers/gao_knowledge_mcp_controller_test.exs apps/gsmlg_admin_web/test/gsmlg/admin_web/live/gao_knowledge_live_test.exs` | 8 passed. Admin and MCP calls against real ESS covered directory navigation, stale/incomplete scans, observed target changes with the same source revision, case sensitivity, reserved supporting files, and the two-tool contract. |
| `mix test apps/gsmlg_gao_knowledge/test apps/gsmlg_config/test/gsmlg/config/gao_knowledge_config_test.exs apps/gsmlg_web/test` | Gao Knowledge 54 passed and scoped configuration 3 passed. Public web 203 tests, 1 failure in the existing home page locale assertion. |
| `mix npm.ci` and `npm test` | Frozen install passed and 86 JavaScript tests passed. |
| `MIX_ENV=dev mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict` and `git diff --check` | Passed. ESS formatting and whitespace checks passed. |
| `MIX_ENV=dev mix dialyzer` | Exit 2 with 157 warnings, 0 skips. No findings in the new knowledge code or the embedded ESS adapter. The existing CI Dialyzer job remains non-blocking. |

The first signed run reproduced a blocked multipart abort and an intermittent HTTP 500 from losing PUTs. A definitive namespace rejection now releases the multipart completion claim. The HTTP 500 trace located concurrent `:ets.new/2` calls from the rate limiter before object publication. The signed reruns used the limiter with supervised ETS ownership and verified namespace rejection with HTTP 409. The new host regression initially returned `:ignore` with the policy disabled. The repaired startup path rejects those reservations.

An expanded signed run used a disposable copy of `scripts/test/gao_knowledge_ess.exs` with the race loop changed from 16 to 64 iterations. The first final-source stress attempt hit the default 60-second ExUnit test timeout. The rerun set `ExUnit.start(timeout: 300_000)` in the disposable copy and ran `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile closeout-stress-budget.exs`. All 11 tests passed in 191.6 seconds. All 64 races checked the resulting heads and listing. The checked-in 16-iteration test passed with its normal timeout.

The full local `mix test --seed 277780` run reported 2,474 tests and doctests, 4 failures and 14 exclusions. The failures were the OAuth schema assertion reproduced against the baseline schema, the homepage locale assertion also reproduced in hosted CI, an Admin Proxy Rules rendering assertion, and a Browser Agent screenshot assertion. This full pass preceded the final host guard and inventory classification changes. Focused checks were rerun against both. An earlier `mix test --no-compile` run also lacked generated Hologram assets. The normal test command rebuilt them and the eight corresponding failures cleared.

Local command logs are retained under `/tmp/gao-knowledge-repair.DOdEUh`. The final review logs use the `closeout-` prefix and the published-pin checks use `pinned-`. The disposable PostgreSQL service was stopped after verification.

### Initial published pin qualification

The unmodified `bash scripts/bootstrap_ess.sh` fetched the exact ESS commit from GitHub into a new checkout. A second invocation verified the clean checkout. The test build used the normal `.ess-source` dependency path.

- `MIX_ENV=test mix deps.get` and `mix deps.compile ex_storage_service ex_storage_service_s3` completed, and `mix compile --warnings-as-errors` passed. The Mix and npm lockfiles matched the repository copies.
- `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_ess.exs` passed 11 tests. `mix format --check-formatted` passed.
- `MIX_ENV=prod mix npm.ci` passed. An additional `MIX_ENV=prod mix compile --warnings-as-errors` stopped on undefined `:httpd_util.convert_request_date/1` warnings in the unchanged Proxy Rules source and persistence modules.
- The release workflow's standard `MIX_ENV=prod mix compile` passed. The reused production build lacked the QuickBEAM and Vize native libraries for asset compilation. The supported `mix deps.compile duskmoon_quickbeam --force` and `mix deps.compile duskmoon_vize --force` commands restored them in the review build.

### Hosted workflow and publication

Attempt 1 of GitHub Test run `46593345794` failed before ExUnit, with HTTP 618 fetching the locked QuickBEAM 10.1.12 Linux GNU NIF. The original immutable artifact was recovered locally and verified against the package and GitHub SHA-256 `7e55ba46d76f523524e467162ad61276237466176d2df604bf3e350110b56fa5`. `ZIGLER_PRECOMPILED_GLOBAL_CACHE_PATH` pointed to a disposable cache for `mix deps.compile duskmoon_quickbeam --force`, which compiled 179 files and installed the checksum-verified NIF. Attempt 2 stopped earlier in Ubuntu APT after mirror fetch failures. Attempt 3 completed dependency installation and ran ExUnit on the published baseline. It failed the public homepage locale assertion and skipped the subsequent signed ESS and storage-flow workflow steps. [GitHub Test run](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/46593345794)

Commit `413fe7b5` made the existing homepage title test explicitly request English. Hosted Test run `46808339848` passed the full configured suite, including 203 web tests, 11 signed ESS contract tests, 7 ESS/PostgreSQL flow tests and 86 JavaScript tests. The recovered dependency download and the previously skipped signed steps completed in that run. The local migration rehearsal and the newly added regressions were verified separately. [GitHub Test](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/46808339848)

Hosted CI `46808339834` completed the version checks, strict compilation, format and Credo successfully. Dialyzer logged 157 warnings and zero skips under the existing non-blocking policy. [GitHub CI](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/46808339834)

The separately authorized release `v5.13.15` completed all ten release jobs from `e092e4ff84eb9a67cef6abb325f7504baa5a7a34`. Its version-stamped tag points to `088ea94e84b0cbb01ed26bb2049d596da2937222`, whose parent is that workflow input. The release has seven archives. Both GHCR tags `v5.13.15` and `latest` resolved to OCI index digest `sha256:f59b740e62e44c3fc6c4e864e0844bb7d099089b89fa957c1da8a6c4aa9d7c45` during revalidation. Its application image targets Linux amd64. [GitHub release](https://github.com/gsmlg-dev/gsmlg_umbrella/releases/tag/v5.13.15) · [Release run](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/46771406889)

ESS CI and Test passed on the published ESS commit. [ESS CI](https://github.com/gsmlg-opt/ex_storage_service/actions/runs/46689492418) · [ESS Test](https://github.com/gsmlg-opt/ex_storage_service/actions/runs/46689492454)

## Acceptance and remaining scope

R01–R22 are verified across the focused suites, the real Concord commit race, signed S3, external Admin/MCP, and the isolated migration and archive rehearsal. No repair acceptance gate remains blocked. The production-mode strict compile warning documented above is in the unchanged Proxy Rules application. The production compile used by the published release succeeded. Production migration and deployment were outside the authorized verification scope.
