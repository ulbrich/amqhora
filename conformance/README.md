# Amqhora conformance tests

Generated from the Lean specification by `make conformance`. Do not edit these
files; change the specification instead. `make check` fails if they are out of
date. License: CC0 1.0.

Every implementation runs all cases and must produce exactly the expected
results.

| File | Slice |
|---|---|
| `tree.json` | The folder tree and app properties |
| `content.json` | Content and versions (with tree operations in between) |

Both files have the same format.

## Format

```json
{
  "format": "amqhora-conformance/1",
  "slice": "tree",
  "cases": [
    {
      "name": "create folders and files",
      "created_at": 1700000000000,
      "chunk_size": 4194304,
      "steps": [
        { "op": "create_folder", "id": "…01", "parent": "…00", "name": "Docs",
          "now": 1700000001000, "expect": "ok" }
      ],
      "final": { "nodes": [ … ], "versions": [ … ], "blobs": [ … ], "tombstones": [ … ], "properties": [ … ] }
    }
  ]
}
```

To run a case:

1. Create an empty container with `meta.chunk_size = chunk_size`. Its clock
   returns `created_at`; its own container ID can be anything (it is not part
   of the dump).
2. For each step, set the clock to `now` (if present) and run `op`. For
   `create_folder` and `create_file`, the next ID the container generates must
   be `id`; for `write` and `revert`, it must be `new_version_id`.
3. Compare the result with `expect`: `"ok"`, or the error code
   (`NOT_FOUND`, `ID_TAKEN`, `HARD_DELETED`, `INVALID_NAME`, `NOT_A_FOLDER`,
   `IS_ROOT`, `NAME_TAKEN`, `CYCLE`, `IN_TRASH`, `NOT_IN_TRASH`,
   `NOT_DELETABLE`, `NOT_A_FILE`, `NESTED_TOO_DEEP`, `INVALID_PROPERTY`,
   `NOT_WRITABLE`, `INVALID_MEDIA_TYPE`, `INVALID_TEXT`, `VERSION_TOO_LONG`). A failed step must not change anything, and neither does
   a step that succeeds without anything to change (renaming to the same name,
   for example): no timestamp and no `change_count` moves.
4. After the last step, compare the canonical dump with `final`, and read every
   version's content back: its SHA-256 must be the version's `blob`.

| Operation | Fields |
|---|---|
| `create_folder`, `create_file` | `id`, `parent`, `name`, `now` |
| `rename` | `id`, `name`, `now` |
| `move` | `id`, `parent`, `now` |
| `soft_delete` | `id`, `now` |
| `restore` | `id`, `name` (new name or `null`), `now` |
| `purge` | `id` |
| `set_deletable`, `set_writable` | `id`, `value` (`true` or `false`), `now` |
| `write` | `id` (the file), `new_version_id`, `content`, `media_type`, `comment`, `created_by` (both may be `null`), `now` |
| `set_head` | `id` (the file), `version_id`, `now` |
| `revert` | `id` (the file), `version_id` (the one to copy), `new_version_id`, `comment`, `created_by`, `now` |
| `set_property` | `key`, `value` (text); no `now`: app properties carry no timestamps |
| `remove_property` | `key`; removing a key that is not set succeeds and changes nothing |

`content` is text; the bytes are its UTF-8 encoding.

IDs are 32 lowercase hex digits (a UUID without dashes). Times are Unix
milliseconds.

### Canonical dump

```json
{
  "nodes": [
    { "id": "…", "parent": "…" | null, "type": "root" | "folder" | "file",
      "name": "…", "head": "…" | null, "is_writable": true, "is_deletable": true, "change_count": 0,
      "created_at": 0, "updated_at": 0, "changed_at": 0, "deleted_at": 0 | null }
  ],
  "versions": [
    { "id": "…", "node": "…", "parent": "…" | null, "version": "2.1.1",
      "blob": "<sha-256 hex>", "media_type": "text/plain", "comment": "…" | null,
      "created_by": "…" | null, "created_at": 0, "deleted_at": 0 | null }
  ],
  "blobs": [ { "hash": "<sha-256 hex>", "size": 10, "chunks": [4, 4, 2] } ],
  "tombstones": [ { "id": "…", "kind": "node" | "version" } ],
  "properties": [ { "key": "…", "value": "…" } ]
}
```

Nodes, versions and tombstones are sorted by ID (byte order, which equals the
order of the hex strings), blobs by hash, properties by key (byte order of
the UTF-8 encoding, SQLite's `BINARY` collation). `chunks` lists the sizes of the
blob's chunks in order.
