# Gao Knowledge repair

Task `GAO-KNOWLEDGE-REPAIR-001`.

## Source and delivery

The umbrella started from clean `main` at `bb297ba8366cf25f826cdcce035486955e211f43`. ESS upstream `main` and the umbrella's published pin both resolved to `e041054ad2c8be4d40d990d258e6449d353ba050`. Initial qualification used working trees over those bases. The separate, normal ESS checkout is `/home/gao/Workspace/gsmlg-opt/ex_storage_service-repair`. Its changed-file SHA-256 fingerprint is `e1ebd74aa8f7357f27aa762bdf9ea51dc2dee64c793aa7dbb9ca877db421e9d8`. This hashes the concatenation of each sorted repository-relative path, a NUL byte and the raw SHA-256 digest of the file. The umbrella includes an additive PostgreSQL migration for projection format versioning and the explicit `namespace_policy = "dedicated-bucket"` opt-in. Package versions and ecosystem lockfiles retain their baseline values.

ESS published the reviewed changes to `main` at `c35da38a467bbc8c18aa4d722f67c5968ce11a22`. The umbrella now pins that commit in `ess-source.lock`. [ESS source revision](https://github.com/gsmlg-opt/ex_storage_service/commit/c35da38a467bbc8c18aa4d722f67c5968ce11a22) · [ESS tracking issue #31](https://github.com/gsmlg-opt/ex_storage_service/issues/31)

The umbrella implementation and published pin are recorded at `6d7505716c5de8bb3604c9301d2e604905a12ad1`.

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

Local results came from the disposable review build. Signed and migration tests use real ESS, Concord and PostgreSQL. The authenticated Admin/MCP run enabled knowledge storage through TOML and applied the additive migrations to an isolated database.

| Command | Result |
| --- | --- |
| `bash scripts/bootstrap_ess.sh` in the source checkout | Passed for the existing published pin. Compiling with that pin emitted undefined-module warnings for the new filesystem namespace API. |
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

### Published pin verification

The unmodified `bash scripts/bootstrap_ess.sh` fetched the exact ESS commit from GitHub into a new checkout. A second invocation verified the clean checkout. The test build used the normal `.ess-source` dependency path.

- `MIX_ENV=test mix deps.get` and `mix deps.compile ex_storage_service ex_storage_service_s3` completed, and `mix compile --warnings-as-errors` passed. The Mix and npm lockfiles matched the repository copies.
- `MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start --no-compile scripts/test/gao_knowledge_ess.exs` passed 11 tests. `mix format --check-formatted` passed.
- `MIX_ENV=prod mix npm.ci` passed. An additional `MIX_ENV=prod mix compile --warnings-as-errors` stopped on undefined `:httpd_util.convert_request_date/1` warnings in the unchanged Proxy Rules source and persistence modules.
- The release workflow's standard `MIX_ENV=prod mix compile` passed. The reused production build lacked the QuickBEAM and Vize native libraries for asset compilation. The supported `mix deps.compile duskmoon_quickbeam --force` and `mix deps.compile duskmoon_vize --force` commands restored them in the review build.

### Hosted workflow and publication

Attempt 1 of GitHub Test run `46593345794` failed before ExUnit, with HTTP 618 fetching the locked QuickBEAM 10.1.12 Linux GNU NIF. The original immutable artifact was recovered locally and verified against the package and GitHub SHA-256 `7e55ba46d76f523524e467162ad61276237466176d2df604bf3e350110b56fa5`. `ZIGLER_PRECOMPILED_GLOBAL_CACHE_PATH` pointed to a disposable cache for `mix deps.compile duskmoon_quickbeam --force`, which compiled 179 files and installed the checksum-verified NIF. Attempt 2 stopped earlier in Ubuntu APT after mirror fetch failures. Attempt 3 completed dependency installation and ran ExUnit on the published baseline. It failed the public homepage locale assertion and skipped the subsequent signed ESS and storage-flow workflow steps. [GitHub Test run](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/46593345794)

The source push carries the published ESS revision and uses the existing bootstrap in CI and release workflows. The local and hosted results are recorded separately. No production data, release publication or deployment was exercised.

ESS CI and Test passed on the published ESS commit. [ESS CI](https://github.com/gsmlg-opt/ex_storage_service/actions/runs/46689492418) · [ESS Test](https://github.com/gsmlg-opt/ex_storage_service/actions/runs/46689492454)
