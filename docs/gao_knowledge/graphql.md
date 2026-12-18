# Gao Knowledge Admin GraphQL API

Send one JSON object per `POST /api/gao_knowledge/graphql` on the Admin host.
Use `Authorization: Bearer <admin-access-token>`, `Content-Type: application/json`
and `Accept: application/json`. See [Admin API access](operator-runbook.md#admin-api-access)
for token issuance, upgrade and browser Origin requirements. This endpoint has
no public-site route or browser session login.

Set `query` to the GraphQL document. Pass `variables` as a JSON object,
or omit it or send `null` when no variables are needed. Set `operationName`
to the operation to run when the document contains several.
For example, the following request lists the configured bundle IDs.

```json
{"query":"query Libraries { bundles { id } }","operationName":"Libraries","variables":{}}
```

## Browse and search

```graphql
query Browse($bundle: String!) {
  directory(bundle: $bundle, path: "", page: 1, pageSize: 25) {
    directories files page pageSize totalEntries totalPages snapshot
  }
  search(bundle: $bundle, term: "design", page: 1, pageSize: 25) {
    page total results { path title kind }
  }
}
```

Use `{"bundle":"library"}` for the default development bundle. Paths are exact
and relative to the bundle. A directory page counts direct children with
folders first. Restart paging if the ESS `snapshot` changes. Search reads the
local projection, which can lag behind ESS. Supply at least one of `term`,
`type` and `tag`. Both queries accept page sizes 10, 25, 50, 100 or 200.

## Read a file

```graphql
query Read($bundle: String!, $path: String!, $cursor: String) {
  read(bundle: $bundle, path: $path, cursor: $cursor) {
    text revision cursor truncated byteCount startByte endByte startLine endLine
    versionId digest size
    diagnostics { code message field location { line column } }
    diagnosticsTruncated diagnosticsOmitted
  }
}
```

Start with `{"bundle":"library","path":"design.md"}`. Use the exact returned
`revision` for an edit. The first read can optionally specify `revision`,
`startLine`, `lineCount` or `maxBytes`. Subsequent reads take only `bundle`,
`path` and the returned `cursor`. Lines start at 1. Byte offsets start at 0
with an exclusive end. A page may split a long line at a UTF-8 boundary.
Concatenate the returned text without inserting separators. If the pinned
version becomes unavailable, restart from a fresh read.

## Edit at the expected revision

```graphql
mutation Edit($input: EditInput!) {
  edit(input: $input) {
    operationId committed changed versionId revision freshReadRequired
    indexState indexedRevision semanticIndex { status }
    summary {
      replacementCount beforeBytes afterBytes
      diagnostics { code message }
      diagnosticsTruncated
    }
  }
}
```

Use the following shape for `variables`. Replace the example revision and
generate a fresh request ID for each logical edit.

```json
{
  "input": {
    "bundle": "library",
    "path": "design.md",
    "expectedRevision": "<revision from read>",
    "requestId": "<unique request ID>",
    "edits": [{"oldText": "original line", "newText": "replacement line"}]
  }
}
```

Each old span must occur exactly once in the original text and the spans
must be disjoint. All replacements commit together. An empty file accepts a
single replacement with empty `oldText`. The file must already exist.
See the [shared read and edit limits](operator-runbook.md#routine-operations-and-limits).

The same account and bundle share request IDs and revision tokens across MCP
and GraphQL. Retry an interrupted edit with identical input. If another edit
has since replaced the committed revision, the original receipt still has its
`operationId` and `freshReadRequired` is true. Local and semantic index status
describe the edit's revision. Semantic indexing is optional and applies only
to projected concepts. Its internal revision IDs cannot be used for editing.

## Handle errors

Check `errors` even on HTTP 200. A domain error has a field path and a code in
`errors[].extensions.code`. Partial query data can coexist with an error.

| Code | Action |
|---|---|
| `revision_conflict` | Read the current text and resolve the conflict before submitting a new request ID. |
| `idempotency_conflict` | Check the prior request. Reuse its ID only for the identical edit. |
| `operation_pending` | Retry the same input with backoff. |
| `missing_match`, `ambiguous_match`, `overlapping_edits` | Select unique, disjoint spans from the same read. |
| `invalid_range`, `version_unavailable` | Check the range or restart the read with the current revision. |

HTTP 400 indicates an invalid request envelope. HTTP 401 or 403 indicates
an authorization or Origin failure. HTTP 415 requires a JSON request body.
Documents are limited to 64 KiB, 5,000 tokens and complexity 500. Use
variables for replacement text.
