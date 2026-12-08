# Amqhora Container Format

An open file format that stores **a tree of files and folders, with a version
history per file, in one SQLite database**. It plays the role that ZIP plays
for `.docx`, `.odt`, `.epub` or `.jar`, but a container can be edited in place,
queried with SQL and kept consistent with transactions.

And the name? An "amphora" with a twist as reference to SQLite as ancient
clever "storage and transport jar with a pointed bottom and characteristic 
shape and size which fit tightly against each other in storage rooms and 
packages" (Wikipedia)

> **Status:** draft. Schema version 1 is not frozen yet; the name and the magic
> number may still change. The folder tree, content, versions and app
> properties are specified in Lean, proven in part, and implemented in Dart and
> Go, which pass all conformance tests. Pruning, merging, previews, encryption
> and signatures are designed (section 6) but not implemented. Section 8.6 has
> the details.

```mermaid
flowchart LR
  subgraph file["ACME Report.amqhora.example (one SQLite file)"]
    direction TB
    meta["meta (container_properties)"]
    nodes["nodes (folder tree)"]
    versions["versions (version tree per file)"]
    blobs["blobs, blob_chunks (content, stored once per SHA-256)"]
    tomb["tombstones (IDs of deleted)"]
    nodes --> versions --> blobs
  end
  app["Your app"] -- "Dart or Go library" --> file
  sql["Any SQL tool"] -. "read-only queries" .-> file
```

**Why SQLite rather than ZIP:** changing one file updates a few pages in a
transaction instead of rewriting an archive; a crash during a save rolls back
instead of breaking the file; metadata lives in tables with constraints instead
of a manifest kept in sync by hand; and "all Markdown files changed this week"
is one `SELECT`. D. Richard Hipp made this case already many years ago in
[SQLite As An Application File Format](https://sqlite.org/appfileformat.html);
Amqhora builds on that idea and extends with e.g. versioning. Section 9
compares Amqhora with ZIP and other formats.

## Contents

1. [Quick start](#1-quick-start)
2. [Concepts](#2-concepts)
3. [Operations and errors](#3-operations-and-errors)
4. [Data model](#4-data-model)
5. [Rules for readers and writers](#5-rules-for-readers-and-writers)
6. [Designed, not yet implemented](#6-designed-not-yet-implemented)
7. [Open decisions](#7-open-decisions)
8. [Specification and implementations](#8-specification-and-implementations)
9. [Prior art and alternatives](#9-prior-art-and-alternatives)
10. [Credits and kudos](#10-credits-and-kudos)
11. [References](#11-references)
12. [Licences](#12-licences)
13. [Appendix: the schema](#appendix-the-schema)

---

## 1. Quick start

### Use a library

```dart
import 'dart:convert';
import 'package:amqhora/native.dart';

final container = createContainer('notes.amqhora');
final docs = container.createFolder('Docs');                  // in the root
final readme = container.createFile('README.md', parent: docs);
final v1 = container.write(readme, utf8.encode('# Notes'), mediaType: 'text/markdown');
container.write(readme, utf8.encode('# Notes\n'), mediaType: 'text/markdown');  // version "2"
container.setHead(readme, to: v1);                             // back to "1"
container.write(readme, utf8.encode('# Draft'), mediaType: 'text/markdown');    // branch "1.1.1"
container.close();
```

```go
c, err := amqhora.Create(ctx, "notes.amqhora")
docs, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
readme, err := c.CreateFile(ctx, docs, "README.md")
v1, err := c.Write(ctx, readme, []byte("# Notes"), "text/markdown")
if errors.Is(err, amqhora.ErrNameTaken) { /* same codes in every language */ }
```

Full examples and API notes: [`impl/dart/README.md`](impl/dart/README.md),
[`impl/go/README.md`](impl/go/README.md).

### Work on this repository

```sh
make setup    # Dart, Go and Flutter (asdf, .tool-versions), Lean (elan, spec/lean-toolchain)
make check    # everything CI checks: schema copies, proofs, conformance, Dart, Go, example app
make help     # all commands
```

| Path | Content |
|---|---|
| `schema/amqhora-1.sql` | The canonical schema. Copies in this README and the implementations are generated (`make schema-sync`) |
| `spec/` | Lean 4: the executable model, proofs, the test generator ([`spec/README.md`](spec/README.md)) |
| `conformance/` | Generated tests every implementation must pass ([`conformance/README.md`](conformance/README.md)); never edit, run `make conformance` |
| `impl/dart/`, `impl/go/` | The implementations |
| `impl/dart/example/` | Amqhora Browser, a Flutter app that shows what is inside a container ([README](impl/dart/example/README.md)) |
| `TODO.md` | Agreed work that is not done yet |
| `CLAUDE.md` | How to change this repository, for people and coding agents |

## 2. Concepts

### 2.1 A tree with an explicit root

A container holds one tree. Files and folders share the `nodes` table
(`type` is `root`, `folder` or `file`). Every container has exactly one
**root**, whose ID is the nil UUID (`00000000-0000-0000-0000-000000000000`).
Top-level nodes have the root as their parent, so "names are unique per
folder" is a single index even at the top. (SQLite treats `NULL` parents as
distinct and would allow duplicates there.)

```mermaid
flowchart TD
  root(("root<br/>nil UUID, depth 0"))
  docs["Docs/ (folder)"]
  readme["README.md (file)"]
  avatar["avatar.png (file)"]
  old["Old/ (folder, soft-deleted)"]
  draft["draft.md (file, in the trash<br/>because Old/ is)"]
  root --> docs
  root --> avatar
  root --> old
  docs --> readme
  old --> draft
  classDef trash fill:#eee,stroke:#999,color:#777,stroke-dasharray: 4 3
  class old,draft trash
```

- Each node has exactly one parent, and only folders and the root are parents.
  A move that would put a folder inside itself fails with `CYCLE`.
- A node is at most **255 levels** below the root (the root has depth 0).
  Creating a node deeper, or moving a folder so that something inside it would
  end up deeper, fails with `NESTED_TOO_DEEP`. The limit keeps recursive
  queries bounded; export to a file system meets path-length limits far
  earlier.
- Folders are optional: a container may keep all its files in the root.

### 2.2 Names

- 1 to 255 **UTF-8 bytes**, the limit of most file systems.
- No `/`, no control characters (U+0000–U+001F, U+007F), not `.` or `..`.
  Anything else fails with `INVALID_NAME`.
- Stored and compared **exactly as given**, byte by byte, and
  **case-sensitive**: `Avatar.png` and `avatar.png` can share a folder. The
  format never normalises Unicode, because languages ship different Unicode
  versions and would disagree. Apps should pass NFC.
- Unique among the nodes of a folder that are not soft-deleted (`NAME_TAKEN`).
  A node inside a soft-deleted folder still holds its name.
- Names Windows forbids (`<>:"\|?*`, `CON`, `NUL`, …) are allowed. Export to
  a file system escapes them and renames case-only pairs on case-insensitive
  file systems.

### 2.3 Versions form a tree per file

Every write adds an **immutable version**. Each version points to its parent;
versions that share a parent are branches. `nodes.head_version_id` marks the
**head**, the current version, and every write adds a child of the head.

```mermaid
flowchart LR
  v1["1"] --> v2["2"] --> v3["3"]
  v1 --> b1["1.1.1"] --> b2["1.1.2"]
  v1 --> c1["1.2.1"]
  b1 --> d1["1.1.1.1.1"]
  head(["head"]) -.-> d1
  classDef headNode fill:#dff0d8,stroke:#3c763d
  class d1 headNode
```

Going back has two forms:

| Operation | Effect | In the diagram |
|---|---|---|
| `set_head(file, version)` | Moves the head; the next write starts a branch from there | `set_head(1)`, then a write gives `1.1.1` |
| `revert(file, version)` | Writes the old version's content and media type again, as a new child of the head | `revert(2)` from head `3` gives `4` with the content of `2` |

Each version has its own `media_type` (an avatar may change from JPEG to PNG),
an optional `comment` (at most 64 KiB) and an optional `created_by` (at most
1 KiB, e.g. `Jane Doe <jane@example.com>`). An empty comment or author is
stored as none; longer ones fail with `INVALID_TEXT`. A media type is
`type/subtype` with optional `;` parameters (`text/plain; charset=utf-8`), at
most 255 bytes, using the characters of RFC 6838 (`INVALID_MEDIA_TYPE`).

#### Version strings

The library generates a **`version` string** for each version, in the style of
RCS revision numbers. It is a display value: the tree is stored in
`parent_id`, and the string is never parsed to rebuild it.

| Situation | Rule | Example |
|---|---|---|
| First version of a file | `1` | `1` |
| Child of a version that has no child yet | Increase the last number | `3` → `4`, `2.1.1` → `2.1.2` |
| Child of a version that already has one (a branch) | Append `.b.1`, with the smallest branch number `b` from that version not used yet | first branch from `1`: `1.1.1`; second: `1.2.1`; from `1.1.1`: `1.1.1.1.1` |
| The computed string already exists in the file | Treat it as a branch | |

Strings are unique per file and never reused. They contain digits and dots
only (positive numbers without leading zeros, like `1.2.2.5`) and are at most
255 bytes long; the schema's CHECK constraint enforces both. Only deeply nested
branches reach the length limit, after about 63 rounds of "go back one
version, then write". A `write` or `revert` whose new string would be longer
fails with `VERSION_TOO_LONG`.

### 2.4 Content is stored once, in chunks

```mermaid
flowchart LR
  va["version 1 of a.txt"] --> blob
  vb["version 3 of b.txt"] --> blob
  blob["blob<br/>hash = SHA-256 of the content<br/>size = 9 MB"] --> c0["chunk 0<br/>4 MiB"]
  blob --> c1["chunk 1<br/>4 MiB"]
  blob --> c2["chunk 2<br/>the rest"]
```

- Versions point to **blobs**, keyed by the SHA-256 of the whole, uncompressed
  content. Identical content is stored once, across versions and files; the
  hash doubles as an integrity check (a mismatch on read is `CORRUPT`).
- A blob's bytes are stored in **chunks** of `meta.chunk_size` bytes (default
  4 MiB, 1 byte to 64 MiB, chosen when the container is created); the last
  chunk is shorter and empty content has none. Every chunk records its size,
  so readers never need the setting. Chunks keep every value far below
  SQLite's 1 GB limit, and a reader needs only one chunk in memory.
- Because the hash covers the whole content, the same content has the same
  hash whatever the chunk size, which merging relies on.
- A blob can be compressed (`deflate`) or sealed (6.4), each chunk on its
  own. The libraries do not write either yet and refuse to read them
  (`UNSUPPORTED_VERSION`).
- Blobs no longer used by any version are removed by garbage collection, not
  by cascade (`gc_blobs`, not implemented yet).

### 2.5 Trash and hard delete

```mermaid
stateDiagram-v2
  [*] --> Live: create_folder / create_file
  Live --> SoftDeleted: soft_delete
  SoftDeleted --> Live: restore (optionally with a new name)
  Live --> Purged: purge
  SoftDeleted --> Purged: purge
  Purged --> [*]: ID kept as a tombstone, never usable again
```

- **Soft delete marks only the node itself.** Its contents count as "in the
  trash" because a folder above them is. Restoring the folder brings back
  exactly what was there; items deleted on their own before stay deleted.
- Nothing can be created in or moved into the trash, and a file in the trash
  takes no content changes (`IN_TRASH`).
- A new node may take the name of a soft-deleted one; restoring it then needs
  a free name (`NAME_TAKEN`), which the app can pass to `restore`.
- **Hard delete** (`purge`) removes the node, everything inside it and all
  their versions. Their IDs go to `tombstones`; using such an ID again fails
  with `HARD_DELETED`.

#### Tombstones

A tombstone is the ID of a hard-deleted node or version: a record that it
existed and was deleted **on purpose**. Copies of a container are merged
(6.2), and a merge is essentially a union: whatever one copy has and the other
lacks is added. Without tombstones, a purge would not survive a merge, because
a copy that lacks a row cannot tell "I never had it" from "I deleted it":

```mermaid
sequenceDiagram
  participant A as Copy A
  participant B as Copy B
  Note over A,B: both have file X
  A->>A: purge X
  Note over B: B still has X
  B->>A: merge
  Note over A: without a tombstone: A lacks X and B has it, so X comes back
  Note over A: with a tombstone: X is known to be deleted and stays deleted
```

Tombstones also make IDs single-use: a purged ID can never name a new node
or version (`HARD_DELETED`), so a later merge cannot mistake a new file for
the old one. Tombstones only grow; each costs one 16-byte ID and its kind.
`export_clean_copy` (planned, see 3.1) drops them, because a fresh copy that was
never shared has nothing to merge with.

### 2.6 Flags: `is_writable` and `is_deletable`

Both default to on and record what the user decided:

| Flag off | Meaning | Still allowed |
|---|---|---|
| `is_writable` (files only) | "From now on I only read this": no new version, no head change (`NOT_WRITABLE`) | Rename, move, deleting the whole file if it is deletable |
| `is_deletable` | "This is protected": no soft or hard delete, also not through a folder above it (`NOT_DELETABLE`) | Everything else |

The protection is **advisory**: anyone with a SQLite tool can change the flags.
It prevents mistakes, not attacks.

### 2.7 IDs and timestamps

- IDs are **UUIDv7** (RFC 9562), stored as 16-byte `BLOB`s, unique across
  nodes and versions (`ID_TAKEN`). Integer keys would be smaller, but IDs must
  stay valid when files move between containers, are referenced from inside
  content, or are compared across copies of a container.
- Times are `INTEGER` Unix milliseconds, UTC.

| Column | Changes when |
|---|---|
| `created_at` | Never (stored explicitly: the time inside a UUIDv7 is not data) |
| `updated_at` | The content changes, i.e. the head moves. For folders it stays `created_at` |
| `changed_at` | Name, parent, role, flags or `deleted_at` change. Merging uses it to pick a winner |
| `change_count` | Any change to the row, for cheap optimistic concurrency |

An operation that would change nothing (renaming to the current name, setting
a flag to its value, moving into the current folder) succeeds and changes
nothing: no timestamp and no `change_count` moves.

### 2.8 Container metadata and app properties

`meta` belongs to the format and is read-only for apps; the libraries expose it
as a typed object (`ContainerInfo` in Dart, `Info` in Go):

| Key | Example | Meaning |
|---|---|---|
| `format` | `amqhora` | Format name |
| `format_version` | `1.0` | Version of this specification |
| `min_reader_version` | `1.0` | Oldest specification version a reader needs to open the file |
| `container_id` | UUIDv7 as text | Identity of this container (and of its copies) |
| `created_at` | `1765170000000` | Unix ms, UTC |
| `created_by` | `ExampleApp 2.3.0` | App that created the container |
| `document_type` | `application/vnd.example.project` | Optional: which kind of app document this is |
| `chunk_size` | `4194304` | Chunk size for new content (2.4) |

Apps keep their own metadata in **`container_properties`**: keys of 1 to 255
UTF-8 bytes, text values of at most 64 KiB (`INVALID_PROPERTY`, key checked
first). Setting a key replaces its value; removing a key that is not set does
nothing. Values are plain text: encode numbers and dates (e.g. ISO 8601), and
never store secrets there (properties are not encrypted).

## 3. Operations and errors

### 3.1 Operations

✅ implemented in Dart and Go and covered by the conformance tests;
📐 designed in this README, not implemented.

| Area | Operation | Status |
|---|---|---|
| Container | `create`, `open` (with the checks of rules R8–R10), `close`, `info` | ✅ |
| Container | `check` (integrity, foreign keys, orphaned blobs), `repair`, `compact` (incremental vacuum) | 📐 |
| App properties | `set_property`, `remove_property`, `property`, `properties` | ✅ |
| Reading the tree | `node`, `children`, `is_in_trash`, `node_at(path)`, `path_of` | ✅ |
| Changing the tree | `create_folder`, `create_file`, `rename`, `move` | ✅ |
| Trash | `soft_delete`, `restore`, `purge` | ✅ |
| Trash | `empty_trash`, `gc_blobs` | 📐 |
| Flags | `set_writable`, `set_deletable` | ✅ |
| Content | `write`, `read` (head or any version), `version`, `versions` | ✅ |
| Content | Streaming reads and writes (`TODO.md`), `copy` | 📐 |
| Versions | `set_head`, `revert` | ✅ |
| Versions | `soft_delete_version`, `restore_version`, `prune` (6.1) | 📐 |
| Merge | `merge(other_copy)` with a conflict report (6.2) | 📐 |
| Previews | `set_preview`, `get_preview`, … (6.3) | 📐 |
| Encryption | `add_password`, `unlock`, `seal`, … (6.4) | 📐 |
| Signatures | `sign_version`, `sign_container`, `verify` (6.5) | 📐 |
| Exchange | `export_clean_copy`, `export` and `import` (folder, ZIP, `sqlar`) | 📐 |

Every implementation also has a canonical **dump** of a container's state as
JSON, which the conformance tests compare.

### 3.2 Error codes

A failed operation changes nothing and reports one of these codes, identical in
every language (messages may differ):

| Code | Meaning | Returned by |
|---|---|---|
| `NOT_FOUND` | No node or version has this ID, or the version belongs to another file | Every operation on an ID |
| `ID_TAKEN` | A node or version already has this ID | `create_*`, `write`, `revert` |
| `HARD_DELETED` | The ID belonged to something purged; it can never be used again | `create_*`, `write`, `revert` |
| `INVALID_NAME` | The name breaks the rules of 2.2 | `create_*`, `rename`, `restore` |
| `NOT_A_FOLDER` | The parent or move target is a file | `create_*`, `move` |
| `IS_ROOT` | Not allowed on the root | `rename`, `move`, `soft_delete`, `restore`, `purge`, `set_*` flags |
| `NAME_TAKEN` | Another node in the folder has the name | `create_*`, `rename`, `move`, `restore` |
| `CYCLE` | The move would put a folder inside itself | `move` |
| `IN_TRASH` | The parent, target or file is in the trash, or the node to soft-delete already is | `create_*`, `move`, `soft_delete`, content operations |
| `NOT_IN_TRASH` | The node to restore is not soft-deleted itself | `restore` |
| `NOT_DELETABLE` | The node or something inside it is protected | `soft_delete`, `purge` |
| `NOT_A_FILE` | Content operations and `set_writable` need a file | `write`, `read`, `set_head`, `revert`, `set_writable` |
| `NESTED_TOO_DEEP` | A node would be more than 255 levels below the root | `create_*`, `move` |
| `NOT_WRITABLE` | The file is read-only | `write`, `set_head`, `revert` |
| `INVALID_MEDIA_TYPE` | Not a media type such as `text/plain; charset=utf-8` | `write` |
| `INVALID_TEXT` | A comment over 64 KiB, an author over 1 KiB, or not valid Unicode | `write`, `revert` |
| `VERSION_TOO_LONG` | The new version string would exceed 255 bytes | `write`, `revert` |
| `INVALID_PROPERTY` | A property key outside 1–255 bytes or a value over 64 KiB | `set_property` |
| `NOT_A_CONTAINER` | Not an Amqhora container, or its schema was changed | `open` |
| `CORRUPT` | Damaged: `PRAGMA quick_check` fails (including a broken CHECK constraint), or content does not match its hash | `open`, `read` |
| `UNSUPPORTED_VERSION` | Needs a newer library: a newer schema, encryption, compressed content | `open`, `read` |

Errors that are not about the format (a busy or full database, I/O, a
cancelled context in Go) pass through as the platform's own errors.

### 3.3 Which error wins

When several errors apply, the first check wins, and the order is part of the
specification. It follows one rule:

1. An operation that creates something checks the **new ID** first
   (`ID_TAKEN`, `HARD_DELETED`).
2. Then it looks up the **node** it works on and checks its kind (`NOT_FOUND`,
   `IS_ROOT`, `NOT_A_FILE`). An argument that refers to the node, such as a
   version of the file, counts as part of the lookup.
3. Then the **arguments** (`INVALID_NAME`, `INVALID_MEDIA_TYPE`,
   `INVALID_TEXT`).
4. Then the **state** of the tree (trash, flags, names).
5. Last, the **limits** that only a large tree or a long history reaches
   (`NESTED_TOO_DEEP`, `VERSION_TOO_LONG`).

`soft_delete` and `restore` are about the node's own trash state, so they
check it right after the lookup. The exact order of every operation is in
`spec/Amqhora/Tree.lean` and `Content.lean`, and the conformance tests check
it. For example:

| Operation | Checks, in order |
|---|---|
| `create_folder`, `create_file` | `ID_TAKEN`, `HARD_DELETED`, `INVALID_NAME`, `NOT_FOUND` (parent), `NOT_A_FOLDER`, `IN_TRASH`, `NAME_TAKEN`, `NESTED_TOO_DEEP` |
| `move` | `NOT_FOUND`, `IS_ROOT`, `NOT_FOUND` (target), `NOT_A_FOLDER`, `CYCLE`, `IN_TRASH`, `NAME_TAKEN`, `NESTED_TOO_DEEP` |
| `write` | `ID_TAKEN`, `HARD_DELETED`, `INVALID_MEDIA_TYPE`, `INVALID_TEXT`, `NOT_FOUND`, `NOT_A_FILE`, `IN_TRASH`, `NOT_WRITABLE`, `VERSION_TOO_LONG` |
| `revert` | `ID_TAKEN`, `HARD_DELETED`, `INVALID_TEXT`, `NOT_FOUND`, `NOT_A_FILE`, `NOT_FOUND` (version), `IN_TRASH`, `NOT_WRITABLE`, `VERSION_TOO_LONG` |

## 4. Data model

```mermaid
erDiagram
  nodes ||--o{ nodes : "parent_id"
  nodes ||--o{ versions : "node_id"
  nodes |o--o| versions : "head_version_id"
  versions ||--o{ versions : "parent_id"
  versions }o--|| blobs : "blob_hash"
  blobs ||--o{ blob_chunks : "blob_hash"
  nodes ||--o{ node_properties : "node_id"
  nodes ||--o{ previews : "node_id"
  versions ||--o{ signatures : "version_id"
  nodes {
    blob id PK "UUIDv7, root = nil UUID"
    blob parent_id FK "NULL only for the root"
    text type "root, folder or file"
    any name "TEXT plain, BLOB sealed"
    blob head_version_id FK "files only"
    int is_writable
    int is_deletable
    int deleted_at "soft delete"
  }
  versions {
    blob id PK "UUIDv7"
    blob node_id FK
    blob parent_id FK "NULL = first version"
    text version "1, 2, 2.1.1"
    blob blob_hash FK
    text media_type
  }
  blobs {
    blob hash PK "SHA-256"
    int size
    text compression
    text encryption
  }
  blob_chunks {
    blob blob_hash PK
    int seq PK
    int size
    blob data
  }
```

Three kinds of tables are not in the diagram, because they have no foreign
keys, on purpose:

- **`meta` and `container_properties`** (2.8) describe the container as a
  whole, not any row in it. There is exactly one set per file, so the file
  itself is the relationship: like the header of a file format, stored as
  key-value rows so new keys need no schema change.
- **`tombstones`** (2.5) remembers rows that no longer exist. A foreign key
  must point at an existing row, and a cascading one would delete the
  tombstone together with its row. One table also covers two kinds of rows,
  nodes and versions (`kind`). Triggers keep the link instead: deleting a node
  or version adds its tombstone (`nodes_tombstone`, `versions_tombstone`), and
  inserting a row with a tombstoned ID is refused (`nodes_parent_insert`,
  `versions_insert_check`).
- **`encryption_keys`** (6.4) is referenced from inside sealed values: each
  sealed value starts with the `key_id` of its data key, so the link is in the
  bytes of a value, not in a column.

| Table or view | Holds |
|---|---|
| `meta` | Format-owned container metadata (2.8) |
| `container_properties` | The app's own container metadata (2.8) |
| `nodes` | The tree (2.1), names (2.2), flags (2.6), the head of each file |
| `versions` | The version tree of every file (2.3); immutable except `deleted_at` |
| `blobs`, `blob_chunks` | Content, once per hash, in chunks (2.4) |
| `tombstones` | IDs of purged nodes and versions (2.5) |
| `node_properties` | Free-form key-value data per node, for app extensions |
| `previews`, `encryption_keys`, `signatures` | Section 6 |
| View `live_nodes` | Everything not in the trash, with its path, depth and current version |
| View `trash` | Nodes soft-deleted themselves (not their contents) |
| View `version_tips` | Live versions without live children: the branch tips |

Design choices worth knowing:

- **All tables are `STRICT`**, so SQLite enforces column types. `json_valid`
  in a CHECK needs **SQLite 3.38 or later**.
- `nodes.name`, `versions.comment` and `versions.created_by` have type `ANY` on
  purpose: a `TEXT` value is plain, a `BLOB` value is sealed (6.4).
- **Triggers** enforce the tree rules as a second line of defence: valid
  parents, no cycles, nothing new in the trash, frozen read-only files,
  protected nodes, immutable versions, tombstones on delete. The libraries
  check first, so that callers get an error code rather than a trigger
  message.
- `role` says what a file means to the app (`main-document`, `avatar`, …).
  Roles starting with `amqhora:` are reserved.
- **Canonical and derived data:** every table above is canonical. Derived data
  (search indexes, thumbnails, caches) belongs in tables prefixed `cache_`,
  which a reader may drop and rebuild at any time.

The complete schema is in the [appendix](#appendix-the-schema).

## 5. Rules for readers and writers

The keywords MUST, SHOULD and MAY are used as in RFC 2119. Rules have stable
numbers (R1–R13) that code and other documents refer to.

### Identification

- **R1.** A container MUST have `PRAGMA application_id = 0x414D5131` (`AMQ1`,
  at byte offset 68 of the file) and `PRAGMA user_version` set to the schema
  version.
- **R2.** The basic file extension is `.amqhora`. Apps SHOULD use their own
  extension or a double one such as `ACME Report.amqhora.example`, and SHOULD set
  `meta.document_type`. The media type SHOULD follow GeoPackage's pattern,
  e.g. `application/vnd.amqhora+sqlite3`, to be registered with IANA.

### Every connection

- **R3.** Writers MUST run `PRAGMA foreign_keys = ON` on every connection. The
  setting is not stored in the file; without it, cascades silently do nothing.
- **R4.** Readers and writers SHOULD run `PRAGMA trusted_schema = OFF`.

### Files at rest

- **R5.** `PRAGMA auto_vacuum = INCREMENTAL` MUST be set when the file is
  created, before anything else is written, so the file can shrink later.
- **R6.** A closed container MUST be a single file (`journal_mode = DELETE`).
  A writer MAY use WAL while the file is open, but MUST checkpoint and switch
  back before closing, so no `-wal` or `-shm` file travels with it.
- **R7.** Writers SHOULD NOT edit a container in place on a network drive or
  in a cloud-sync folder (iCloud, Dropbox, OneDrive). They SHOULD work on a
  local copy and save atomically: `VACUUM INTO` a temporary file, then rename.

### Untrusted files

A container from someone else can contain malicious triggers or views, which
would run inside the reading app. Readers MUST therefore:

- **R8.** Check `application_id`, `user_version` and `meta.format` before
  anything else.
- **R9.** Compare the schema (`sqlite_schema`) with the canonical DDL of that
  version and refuse unknown triggers and views. Extension tables are allowed
  (R12).
- **R10.** Open with `SQLITE_DBCONFIG_DEFENSIVE`, `trusted_schema = OFF` and
  sensible `sqlite3_limit()` values, and run `PRAGMA quick_check`.

What `open` does in the libraries today (`SQLITE_DBCONFIG_DEFENSIVE` and
`sqlite3_limit()` are still open, see `TODO.md`):

```mermaid
flowchart TD
  start([open]) --> a{"application_id = AMQ1?<br/>a SQLite file at all?"}
  a -- no --> nac[NOT_A_CONTAINER]
  a -- yes --> b{"user_version"}
  b -- "newer than the library" --> unsup[UNSUPPORTED_VERSION]
  b -- "unknown" --> nac
  b -- "1" --> c{"schema equals the canonical DDL?<br/>extras only x_… tables and their indexes"}
  c -- no --> nac
  c -- yes --> d{"PRAGMA quick_check<br/>(also checks CHECK constraints)"}
  d -- fails --> cor[CORRUPT]
  d -- ok --> e{"meta valid?"}
  e -- no --> nac
  e -- yes --> f{"encrypted, or min_reader_version<br/>newer than the library?"}
  f -- yes --> unsup
  f -- no --> ok([open container])
```

### Privacy

- **R11.** Old versions, soft-deleted nodes and free pages (deleted data stays
  on disk until overwritten) all travel with a shared file. Writers SHOULD set
  `PRAGMA secure_delete = ON`, and apps SHOULD offer "export a clean copy"
  (purge, then `VACUUM INTO`) whenever a container is shared.

### Extensions

- **R12.** Apps MAY add tables named `x_<vendor>_<name>`, indexes on them, and
  entries in `node_properties`. Extensions MUST NOT add triggers or views and
  MUST NOT change the core tables.

### Limits

- **R13.** The limits below are fixed by the format, not configurable: a
  container written by one app must open in every other. Where the table names
  an error code, an operation that would exceed the limit fails with it; the
  other hard limits are SQLite's.

| What | Hard limit | Designed for | Reason |
|---|---|---|---|
| Name | 255 UTF-8 bytes (`INVALID_NAME`) | | File systems |
| Folder depth | 255 levels below the root (`NESTED_TOO_DEEP`) | up to 32 | Bounded recursive queries; path length on export |
| Path on export | | up to 1,024 bytes | Windows without long paths allows 260 characters |
| Version string | 255 bytes (`VERSION_TOO_LONG`) | | Reached only by branches of branches of branches |
| `comment` | 64 KiB (`INVALID_TEXT`) | a few lines | A comment, not a document |
| `created_by` | 1 KiB (`INVALID_TEXT`) | a name and an address | |
| `media_type` | 255 bytes (`INVALID_MEDIA_TYPE`) | | |
| App property | key 255 UTF-8 bytes, value 64 KiB (`INVALID_PROPERTY`) | short values | Metadata, not content |
| One version of one file | none (chunks, 2.4) | up to 1 GB | Copying and hashing take time |
| Chunk | 64 MiB | 4 MiB | Memory per chunk while reading or writing |
| Nodes per container | none | up to 100,000 | About 0.8 KB of metadata per file with 3 versions |
| Container size | 281 TB (SQLite) | up to 10 GB | Copying, syncing and `VACUUM INTO` get slow beyond |

Below about 100 KB per file, SQLite reads content faster than the file system
does ([SQLite's measurement](https://sqlite.org/fasterthanfs.html)), so many
small files are the format's best case.

## 6. Designed, not yet implemented

The schema already contains the tables for these features, so adding them
needs no schema change. Each follows the same path as the implemented slices:
Lean model, generated tests, then both implementations (8.5).

### 6.1 Version trash and pruning

- A single version can be soft-deleted (only `deleted_at` changes); the head
  cannot be, and neither can a version of a read-only file.
- `nodes.keep_copies` says how many **previous versions are kept per branch**:
  `0` (default) keeps only each branch's tip, `n` keeps the tip plus `n`
  previous versions, `NULL` keeps everything.
- The head, every branch tip and every signed version are always kept.
  Pruning runs in the same transaction as the save that makes it necessary,
  and when `keep_copies` is lowered. A pruned version's children are
  re-attached to its parent. Soft-deleted versions do not count as copies;
  they stay until the trash is emptied.
- Version strings must stay unique after versions are deleted (`TODO.md`).

### 6.2 Merging copies of a container

Two copies with the same `meta.container_id` can be merged, for example after
a file went back and forth by email or was edited on two devices. Containers
with different IDs are not merged; their files are imported.

Merging works because IDs are globally unique and versions never change: the
result is essentially the union of both copies. **Merging is symmetric and
idempotent**: A with B equals B with A, and merging again changes nothing, so
every tie is broken by data, never by which copy came first.

```mermaid
flowchart LR
  A[("copy A")] --> m{{"merge, one transaction"}}
  B[("copy B")] --> m
  m --> s1["1 blobs: union"] --> s2["2 tombstones: union,<br/>hard-delete their rows"] --> s3["3 nodes: later changed_at wins"]
  s3 --> s4["4 versions: union"] --> s5["5 version strings:<br/>renumber duplicates"] --> s6["6 heads"] --> s7["7 signatures, previews"] --> s8["8 prune"]
  s8 --> R[("merged copy<br/>+ conflict report")]
```

1. **Blobs:** add the missing ones. Sealed blobs need the same data key in
   both copies; otherwise the files are imported and re-encrypted.
2. **Tombstones:** combine both copies' tombstones and hard-delete every row
   that has one. **A hard delete is final**, also against a copy in which the
   row was made non-deletable later (reported as a conflict). Triggers refuse
   any ID with a tombstone.
3. **Nodes:** add the missing ones. For nodes in both copies, the row with the
   later `changed_at` wins name, parent, role, flags, `keep_copies` and
   `deleted_at`; on equal times, the row whose values sort higher byte by byte.
   Soft deletes are applied last, so new files can still be placed in folders
   the other copy deleted.
4. **Versions:** add the missing ones. Versions in both copies can differ only
   in `parent_id` (pruning) and `deleted_at`: the closest parent that still
   exists wins; a version deleted in either copy stays deleted.
5. **Version strings:** if two versions of a file have the same string, the
   one with the larger ID is renumbered by the branch rule (2.3). Signatures
   therefore do not cover version strings.
6. **Heads:** if one head is an ancestor of the other, the newer one wins.
   Otherwise both copies changed the file: the head with the later
   `created_at` (on equal times, the larger ID) wins and the other stays a
   branch tip, so nothing is lost.
7. **Signatures and previews:** add missing ones; for previews of the same
   node and size, the newer one wins.
8. **Pruning** runs again with each file's `keep_copies`.

| Conflict | Fix, reported to the app |
|---|---|
| Both copies changed the same file | The later save becomes the head, the other a branch tip |
| Two live nodes with the same name in one folder | The one with the later `changed_at` (equal: larger ID) gets a suffix, e.g. `notes (2).md` |
| Concurrent moves create a cycle | The node moved later (equal: larger ID) goes to the root |
| Concurrent moves nest deeper than 255 levels | Open, see `TODO.md` |
| A new file ended up in a folder the other copy deleted | It stays in the trash with its folder |
| Hard-deleted in one copy, made non-deletable in the other | The hard delete wins |

Winners are chosen by device clocks, so a device with a wrong clock can win
where it should not; hybrid logical clocks would fix this without a format
change. With `keep_copies = 0`, the common ancestor of two edits is usually
gone, so both versions are kept and comparing their content is up to the app.

### 6.3 Previews

`previews` holds images that file managers and apps can show without opening
the app. **The app decides what gets a preview**; the library only stores
images and never renders anything.

- A preview belongs to a node; the root's previews stand for the container.
- Several sizes per node (`max_px` is the longest side, 16–4,096), as PNG,
  JPEG or WebP, stored raw.
- If a node's content is sealed, its previews MUST be sealed too.
- Previews are not versioned and not part of the tree, the trash or
  signatures.
- Operations: `set_preview(node, image, max_px)`,
  `set_container_preview(image, max_px)`, `use_as_container_preview(node)`,
  `get_preview(node, min_px)`, `list_previews(node)`, `remove_previews(node)`.

OS integrations (Quick Look, Windows thumbnail handlers, Linux thumbnailers)
read the container preview with one query and recognise the format by the
magic number at byte offset 68, whatever the file is called.

### 6.4 Encryption

Two independent options, both optional.

**Whole file:** [SQLCipher](https://www.zetetic.net/sqlcipher/) (or SQLite's
commercial SEE) encrypts every page, hiding names, structure, sizes and times.
The price: every reader needs that SQLite build, the format cannot be detected,
there are no previews for file managers, and one key covers everything. The
format defines nothing for it; apps use it on top.

**Field encryption** seals single values, so structure and metadata stay
readable:

| Field | Sealed form |
|---|---|
| `nodes.name` | `BLOB` in `name`, plus `name_mac` for name uniqueness |
| Content | `blobs.encryption = 'xchacha20poly1305'`, each chunk compressed first, then sealed |
| `versions.comment`, `versions.created_by` | `BLOB` |
| Previews of sealed content | `previews.encryption` |

The app chooses per node and per write what to seal.

```mermaid
flowchart LR
  pw["password"] -- Argon2id --> kek1["key-encryption key"]
  appkey["app key (keychain, server)"] --> kek2["key-encryption key"]
  kek1 -- unwraps --> dk["data key<br/>random, 256 bits"]
  kek2 -- unwraps --> dk
  dk -- HKDF --> k1["sealing key"]
  dk -- HKDF --> k2["name MAC key"]
  dk -- HKDF --> k3["content hash key"]
```

- **Keys.** A random 256-bit data key encrypts everything. `encryption_keys`
  stores it only wrapped, once per way of unlocking: `argon2id` (a password;
  RFC 9106, salt and cost in `kdf_params`) or `raw` (a 256-bit key from the
  app). Several wrappings allow several passwords or a recovery key, and
  changing a password re-encrypts no content. HKDF-SHA-256 (RFC 5869) derives
  separate keys for sealing, name MACs and content hashes.
- **Sealed value:** 1 byte format version (`0x01`), 16 bytes `key_id` of the
  data key, 24 bytes random nonce, then the XChaCha20-Poly1305 ciphertext with
  its 16-byte tag: 57 bytes overhead. Random nonces are safe with XChaCha20.
- **Bound to their place.** The associated data names table, column and row
  (e.g. `nodes.name` and the node ID), so a sealed value copied to another row
  fails to decrypt. A chunk's associated data includes its position, so chunks
  cannot be reordered or moved to another blob; only one chunk needs to be in
  memory.
- **Hashes and uniqueness.** Plain SHA-256 of secret content would confirm a
  guessed file, so sealed blobs are keyed by HMAC-SHA-256 of the plain content.
  `name_mac` is an HMAC of the plain name, so the unique index still rejects
  duplicate names without knowing them.
- **Speed** is not the bottleneck: libsodium seals about 0.5 GB/s even from
  Python, HMAC runs as fast as SHA-256, and unlocking with Argon2id (64 MiB,
  3 passes) takes about 40 ms once per open.

What field encryption does **not** hide, and what an app can do about it:

| Visible without the key | Risk | Possible mitigation |
|---|---|---|
| `role` | Reveals meaning, e.g. `salary-sheet` | Neutral roles, or make `role` sealable |
| `node_properties` values | Apps may put secrets there | Allow sealed `BLOB` values |
| Sizes and lengths | A known document is recognisable by size; name length leaks | Pad names and comments to 32 bytes; optional content padding |
| Compression before sealing | The ratio says something about the content | Do not compress sealed content by default |
| Timestamps, version counts, version strings | When and how often something was edited | Accept |
| Tree structure, `media_type` | How many secret files there are, of which kind | Accept |
| Equal content and equal names | Same `blob_hash`, same `name_mac` | Accept |
| Signer name, public key, certificate | Who signed (a CMS certificate has name and email) | Accept; payloads contain only sealed values |
| `meta`, `container_properties`, extension and `cache_` tables | Whatever the app writes there | Do not store secrets there |

Further rules:

- **Clear metadata is not tamper-proof**: someone without the key can point a
  version to another sealed blob or change its `media_type`. Signatures
  detect this.
- **Sealing an existing file** seals all its versions, comments and previews,
  then removes the plain data from free pages (`secure_delete` plus
  `VACUUM`).
- **Removing a password** removes one wrapping; whoever had the data key keeps
  access to existing copies. Revoking access needs a new data key and
  re-sealing.
- The library never writes plain values of sealed fields to logs, temporary
  files or `cache_` tables.

### 6.5 Signatures

Signatures are optional, can be added by several people, and do **not** make a
file read-only.

| Scheme | For | Trust |
|---|---|---|
| `ed25519` (RFC 8032) | Integrity and authorship, simple and fast | The public key is stored with the signature; whose it is is settled outside the file, as with minisign or SSH signatures |
| `cms` (RFC 5652) | Legally binding signatures (eIDAS) | X.509 chain inside the signature, optionally an RFC 3161 timestamp; compatible with the CAdES profiles of eIDAS |

`payload` holds the exact signed bytes, JSON in RFC 8785 canonical form, so
verification never rebuilds them.

- **Scope `version`:** node ID, version ID, `blob_hash`, size, `media_type`,
  `created_at`, `comment` and `created_by` as stored (sealed values as Base64
  of the sealed bytes). Not the name or path (files can be renamed) and not the
  version string (merges renumber it).
- **Scope `container`:** container ID, time of signing, and the sorted list of
  live files with node ID, version ID and `blob_hash`. Later changes do not
  invalidate it; verification reports "valid, but changed since".
- **Signed versions are never pruned automatically.** Deleting one explicitly
  removes its signatures.
- Operations: `sign_version`, `sign_container`, `verify`, `list_signatures`.
  The library verifies the signature; whether a key is trusted is the app's
  decision.

## 7. Open decisions

### 7.1 Versions per file or snapshots of the whole container

Amqhora versions each file on its own. If files refer to each other (a
document that embeds an image), users may expect "the whole container as it
was on Tuesday". That needs snapshots (commits), as in Git and Fossil: a
`snapshots` table plus a snapshot-to-version mapping modelled on Fossil's
`plink` and `mlink`. To be decided before schema version 1 is frozen.

### 7.2 Public-key recipients

Wrapping the data key for X25519 public keys would let a container be shared
with specific people without sharing a password. The format part is small (one
more `kdf` value and the sender's ephemeral public key in `kdf_params`, as in
libsodium's sealed boxes). The hard part is outside the format: distributing
and trusting key pairs, several devices per person, and revocation. Until
then, an app can wrap its own key per recipient and pass it as a `raw` key.

### 7.3 Deduplicating similar content

Chunks are not deduplicated on their own; identical content is found by the
hash of the whole content. Deduplicating similar versions would need
content-defined chunk boundaries (as in restic or casync) and is not planned.

## 8. Specification and implementations

Amqhora is meant to have several independent implementations that behave
identically. Projects that achieved this (WebAssembly, JSON Schema, Protocol
Buffers) share one lesson: a precise specification catches design bugs, and a
shared test suite keeps implementations from drifting apart.

### 8.1 What defines the format

| Part | Defines | Location |
|---|---|---|
| SQL schema | What a valid file contains | `schema/amqhora-1.sql` |
| Lean 4 model | What every operation does, including the error and its check order | `spec/` |
| This README | Concepts, reasons, rules, byte layouts | `README.md` |
| Conformance suite | The expected result of every generated step; every implementation must pass it | `conformance/` |

If two parts disagree, that is a bug in the specification, fixed in all of
them at once.

```mermaid
flowchart LR
  schema["schema/amqhora-1.sql"] -- "make schema-sync" --> copies["README appendix<br/>impl/dart/lib/src/schema.dart<br/>impl/go/schema.sql"]
  lean["spec/Amqhora/*.lean<br/>model + invariants"] --> proofs["Proofs.lean<br/>(lake build)"]
  lean --> gen["spec/Vectors.lean<br/>checks wellFormed after every step"]
  gen -- "make conformance" --> json["conformance/tree.json<br/>conformance/content.json"]
  json --> dart["Dart runner"]
  json --> go["Go runner"]
  copies --> dart
  copies --> go
```

### 8.2 What the Lean model covers

- **Model:** nodes, versions, blobs, tombstones and properties as abstract
  state; every operation as a function returning a new state or an error code.
  IDs are natural numbers and times are passed in, so results never depend on
  a clock.
- **Proofs:** for every operation and every reachable container, node IDs stay
  unique, tombstones only grow, purged IDs never return, non-deletable nodes
  survive, versions are never lost without a tombstone, and read-only files
  keep their content. `spec/README.md` lists what is proven and what is still
  only checked.
- **Checks:** every other invariant (single root, valid parents, no cycles,
  unique and valid names, depth, version strings, heads, blobs, properties) is
  a computable `State.wellFormed`, which the generator runs after every
  generated step.
- **Test generation:** hand-written scenarios plus pseudo-random operation
  sequences, each step with its expected result, and the final state.

Not covered by proofs: cryptographic primitives (checked against official test
vectors) and byte layouts (defined here).

### 8.3 Requirements for every implementation

- **I1. A validator** that says whether a file is valid, with the defined
  behaviour for invalid files (today: the checks of `open`; `check` follows).
- **I2. The error codes** of 3.2, identical in every language, in the check
  order of 3.3.
- **I3. Replaceable clock and ID source**, so tests can expect exact results.
- **I4. A canonical dump** of the state as JSON (`conformance/README.md`).
- **I5. A bundled SQLite** of version 3.38 or later; system SQLite on mobile
  platforms can be older.
- **I6. No hidden sources of difference:** names are compared as bytes and
  never normalised; no operation reads a clock or random numbers except
  through I3 (the triggers do not either); compressed bytes are never
  compared, hashes always cover the uncompressed content; signature payloads
  contain only integers and strings.

### 8.4 Conformance suite

| Part | Status |
|---|---|
| Operation sequences: steps, expected codes, final dump, content read-back | ✅ `tree.json`, `content.json` |
| Sample files every implementation must accept or reject | 📐 (open checks are unit-tested in each implementation) |
| Merge cases, checked in both directions | 📐 |
| Crypto vectors: keys, nonces, sealed values, MACs, signatures | 📐 |

### 8.5 How the specification changes

```mermaid
flowchart LR
  p["Proposal<br/>(README)"] --> l["Lean model<br/>+ proofs"] --> t["Generated tests"] --> i["Dart and Go pass"] --> r["Release"]
```

The specification is versioned (`meta.format_version`, `PRAGMA user_version`);
`meta.min_reader_version` tells older readers whether they can open a file.

### 8.6 Implementations and status

| Language | Notes |
|---|---|
| Dart | For Flutter on mobile and desktop and for the command line. Synchronous like `package:sqlite3`; the core avoids native-only APIs so web support can follow |
| Go | The second independent implementation, which shows where the specification is vague. Uses `modernc.org/sqlite` (pure Go, no C compiler) |
| Rust, Kotlin, TypeScript | After the specification is stable |

Work proceeds in vertical slices, each complete in Lean, tests and both
implementations before the next.

| Slice | Lean model | Proofs | Conformance tests | Dart | Go |
|---|---|---|---|---|---|
| Folder tree and app properties | ✅ | Partly | 219 cases, 8,427 steps | ✅ | ✅ |
| Versions and content | ✅ | Partly | 217 cases, 8,365 steps | ✅ | ✅ |
| Version trash, pruning (6.1) | – | – | – | – | – |
| Merging (6.2) | – | – | – | – | – |
| Previews (6.3) | – | – | – | – | – |
| Encryption (6.4) | – | – | – | – | – |
| Signatures (6.5) | – | – | – | – | – |

Web support is not planned for version 1. Encryption is not the obstacle
(libsodium has a JavaScript build); a browser cannot edit a user's file in
place, so a container would be imported and exported as a whole.

## 9. Prior art and alternatives

No existing table structure fits, but each of these shaped the design:

| Project | Why not build on it | What Amqhora takes |
|---|---|---|
| **SQL Archive (`sqlar`)**, SQLite | The path is the primary key, so moving a folder rewrites every row below it; no IDs, versions or soft delete. A view named `sqlar` does not help: `sqlite3 -A` checks for the table with `sqlite3_table_column_metadata()`, which fails for views | Deflate as the baseline compression, raw storage when it does not help, export to `sqlar` and ZIP |
| **Fossil SCM** | Its own documentation says the tables are not the format (hash-named artifacts are); delta-compressed content cannot be read with plain SQL; it brings users, sync, tickets and wiki; it versions whole check-ins | Content-addressed blobs, a version graph with explicit parents, cached branch tips (`version_tips`), canonical versus derived tables |
| **Apple Core Data** | A private, undocumented object store that changes between OS releases, with no file or folder concept | A store-level metadata record (`meta`) and a per-row change counter (`Z_OPT`, here `change_count`) |
| **GeoPackage, MBTiles** | Single-domain formats | How to *specify* a SQLite format: `application_id`, required tables, extension rules, a registered media type |
| **Audacity `.aup3`** | An app format, not a container | Its traps: cloud-sync folders, `-wal` sidecar files, files that never shrink |
| **RCS**, **Git** | | RCS revision numbers for version strings; content addressing as a proven model |

When another format is the better choice:

| Alternative | Better when |
|---|---|
| ZIP with a manifest (OPC as in `.docx`, ODF, EPUB) | Third parties must read the files with standard tools and editing in place does not matter |
| Plain `sqlar` | A flat archive is enough: no IDs, versions or soft delete |
| Fossil or libfossil | Whole-container snapshots, merges and sync are the main need |
| A CRDT document (Automerge, Yjs) | Real-time collaboration is a core feature |
| A folder bundle plus Git | Developer workflows; poor for "send this file to someone" |
| OCFL | Long-term archival with versioning on a file system |
| HDF5 or Zarr | Large numeric arrays and scientific data |
| age per blob | Whole files only: about 200 bytes per value is too much for names and comments |
| SQLCipher | Everything must be hidden, including names, structure and sizes (usable on top, 6.4) |

## 10. Credits and kudos

This design stands on the work of others. Thank you to:

- **D. Richard Hipp and the SQLite team** for SQLite, for arguing the case for
  SQLite as an application file format long before us, and for the SQL Archive
  format.
- **D. Richard Hipp and the Fossil contributors** for Fossil, which solved
  versioned files in SQLite with content addressing and a version graph more
  than 15 years ago, and documented it openly.
- **Stephan Beal** for libfossil, which shows Fossil's model as a library.
- **The Open Geospatial Consortium and the GeoPackage authors**, and
  **Mapbox** for MBTiles, for showing how to specify a SQLite-based format.
- **The Audacity team** for moving a widely used app to SQLite project files
  and sharing what that involves.
- **Apple's Core Data engineers**, and **fatbobman** for the clearest public
  description of Core Data's tables.
- **Walter F. Tichy** for RCS and its branch numbering.
- **Linus Torvalds, Junio C Hamano and the Git contributors** for making
  content-addressed storage everyday technology.
- **Kyzer Davis, Brad Peabody and Paul Leach**, authors of RFC 9562 (UUIDv7).
- **Phil Katz and PKWARE** for ZIP, which still deserves its place everywhere
  else.
- **Zetetic** for SQLCipher, and **the SQLite team** for SEE.
- **Frank Denis** for libsodium and minisign.
- **Daniel J. Bernstein** for ChaCha20 and Poly1305, and **Scott Arciszewski**
  for the XChaCha20-Poly1305 specification.
- **Alex Biryukov, Daniel Dinu and Dmitry Khovratovich** for Argon2.
- **Daniel J. Bernstein, Niels Duif, Tanja Lange, Peter Schwabe and Bo-Yin
  Yang** for Ed25519.
- **Russ Housley** for CMS, and **Anders Rundgren, Bret Jordan and Samuel
  Erdtman** for the JSON Canonicalization Scheme.
- **Filippo Valsorda and Ben Cartwright-Cox** for age, which we considered.
- **Andreas Rossberg and the WebAssembly community group** for showing how a
  written spec, formal semantics and a shared test suite keep many
  implementations in line.
- **Leonardo de Moura, the Lean FRO and the Lean community** for Lean 4.
- **Martin Kleppmann and the Automerge contributors**, **Kevin Jahns and the
  Yjs contributors**, **the OCFL editors**, **The HDF Group** and **the Zarr
  developers** for the alternatives we weighed.

## 11. References

**SQLite**
- [SQLite As An Application File Format](https://sqlite.org/appfileformat.html)
- [35% Faster Than The Filesystem](https://sqlite.org/fasterthanfs.html)
- [SQLite Archive Files](https://sqlite.org/sqlar.html) and the [CLI archive support](https://sqlite.org/cli.html#sqlite_archive_support)
- [SQLite shell source (`shell.c.in`)](https://github.com/sqlite/sqlite/blob/master/src/shell.c.in), how `sqlite3 -A` stores folders and links
- [`sqlite3_table_column_metadata()`](https://sqlite.org/c3ref/table_column_metadata.html), why a `sqlar` view is rejected
- [Defense Against The Dark Arts](https://sqlite.org/security.html)
- [How To Corrupt An SQLite Database File](https://sqlite.org/howtocorrupt.html)
- [SQLite Over A Network](https://sqlite.org/useovernet.html)
- [STRICT Tables](https://sqlite.org/stricttables.html), [Foreign Keys](https://sqlite.org/foreignkeys.html), [PRAGMA statements](https://sqlite.org/pragma.html), [Limits](https://sqlite.org/limits.html), [Incremental blob I/O](https://sqlite.org/c3ref/blob_open.html)

**Fossil**
- [Fossil technical overview](https://fossil-scm.org/home/doc/trunk/www/tech_overview.wiki)
- [Fossil file format](https://fossil-scm.org/home/doc/trunk/www/fileformat.wiki)
- [Fossil `schema.c` (GitHub mirror)](https://github.com/drhsqlite/fossil-mirror/blob/master/src/schema.c)
- [libfossil](https://fossil.wanderinghorse.net/r/libfossil)

**Core Data**
- [Apple: Persistent Store Types and Behaviors](https://developer.apple.com/library/mac/documentation/Cocoa/Conceptual/CoreData/PersistentStoreFeatures.html)
- [How Core Data Saves Data in SQLite (fatbobman)](https://fatbobman.com/en/posts/tables_and_fields_of_coredata/)
- [Core Data behind the scenes (iPhone Life)](https://iphonelife.com/blog/31369/unleash-your-inner-app-developer-core-data-behind-scenes)
- [Reverse-engineering a Core Data SQLite file (CocoaDev)](https://cocoadev.github.io/ReverseEnginnerCoreDataModelFromSQLiteFile)

**Specification**
- [WebAssembly specification](https://webassembly.github.io/spec/) and its [test suite](https://github.com/WebAssembly/testsuite)
- [Lean 4](https://lean-lang.org/)
- [JSON Schema test suite](https://github.com/json-schema-org/JSON-Schema-Test-Suite)

**Other formats and standards**
- [GeoPackage](https://www.geopackage.org/)
- [MBTiles specification](https://github.com/mapbox/mbtiles-spec)
- [Audacity](https://github.com/audacity/audacity)
- [Git internals: Git objects](https://git-scm.com/book/en/v2/Git-Internals-Git-Objects)
- [ZIP specification (PKWARE APPNOTE)](https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT)
- [Automerge](https://automerge.org/), [Yjs](https://yjs.dev/), [OCFL](https://ocfl.io/), [HDF5](https://www.hdfgroup.org/solutions/hdf5/), [Zarr](https://zarr.dev/)
- [RFC 9562: UUIDs, including UUIDv7](https://www.rfc-editor.org/rfc/rfc9562)
- [RFC 6838: Media type specifications](https://www.rfc-editor.org/rfc/rfc6838)
- [RFC 2119: Requirement levels](https://www.rfc-editor.org/rfc/rfc2119)
- [Unicode normalization forms (UAX #15)](https://unicode.org/reports/tr15/)

**Encryption and signatures**
- [SQLCipher](https://www.zetetic.net/sqlcipher/), [SQLite Encryption Extension (SEE)](https://sqlite.org/see/)
- [libsodium](https://doc.libsodium.org/), [XChaCha20-Poly1305 (IETF draft)](https://datatracker.ietf.org/doc/html/draft-irtf-cfrg-xchacha)
- [RFC 9106: Argon2](https://www.rfc-editor.org/rfc/rfc9106), [RFC 5869: HKDF](https://www.rfc-editor.org/rfc/rfc5869), [RFC 2104: HMAC](https://www.rfc-editor.org/rfc/rfc2104)
- [RFC 8032: Ed25519](https://www.rfc-editor.org/rfc/rfc8032), [minisign](https://jedisct1.github.io/minisign/)
- [RFC 5652: CMS](https://www.rfc-editor.org/rfc/rfc5652), [RFC 3161: Time-Stamp Protocol](https://www.rfc-editor.org/rfc/rfc3161), [eIDAS regulation (EU) No 910/2014](https://eur-lex.europa.eu/eli/reg/2014/910/oj)
- [RFC 8785: JSON Canonicalization Scheme](https://www.rfc-editor.org/rfc/rfc8785)
- [age](https://age-encryption.org/)

## 12. Licences

Chosen to make adoption as easy as possible:

- **Specification, schema and conformance suite** (this README, `schema/`,
  `spec/`, `conformance/`): [CC0 1.0](LICENSE-CC0), as close to the public
  domain as the law allows, with a fallback licence where copyright cannot be
  waived (e.g. in Germany).
- **Code** (`impl/` and all tooling): [MIT](LICENSE-MIT) or
  [Apache-2.0](LICENSE-APACHE), at your option. Apache-2.0 adds an explicit
  patent grant; MIT stays compatible with GPLv2 projects.

Contributions are accepted under the same terms.

## Appendix: the schema

Generated from `schema/amqhora-1.sql` by `make schema-sync`; edit that file,
not this copy.

<!-- schema:begin -->
```sql
-- Amqhora container format, schema version 1.
-- Canonical source. README.md and the implementations embed copies: run `make schema-sync`.
-- License: CC0 1.0.

PRAGMA auto_vacuum    = INCREMENTAL;  -- must come first, before anything writes to the file
PRAGMA application_id = 1095586097;   -- 0x414D5131 = 'AMQ1'
PRAGMA user_version   = 1;            -- schema version

-- Container-level metadata (format name, spec version, container id, creator, …)
CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) STRICT, WITHOUT ROWID;

-- The app's own container metadata: free keys, text values. Format keys stay in meta.
CREATE TABLE container_properties (
  key   TEXT PRIMARY KEY CHECK (length(CAST(key AS BLOB)) BETWEEN 1 AND 255),
  value TEXT NOT NULL    CHECK (length(CAST(value AS BLOB)) <= 65536)
) STRICT, WITHOUT ROWID;

-- The file and folder tree. Exactly one row of type 'root'.
CREATE TABLE nodes (
  id              BLOB    PRIMARY KEY CHECK (length(id) = 16),          -- UUIDv7; root = nil UUID
  parent_id       BLOB    REFERENCES nodes(id) ON DELETE CASCADE,       -- NULL only for the root
  type            TEXT    NOT NULL CHECK (type IN ('root', 'folder', 'file')),
  name            ANY     NOT NULL,                                     -- TEXT: plain, case-sensitive, not normalised (apps pass NFC); BLOB: sealed
  name_mac        BLOB,                                                 -- sealed names only: keyed hash for uniqueness
  role            TEXT,                                                 -- app meaning, e.g. 'main-document'
  head_version_id BLOB    REFERENCES versions(id) DEFERRABLE INITIALLY DEFERRED,
  keep_copies     INTEGER DEFAULT 0 CHECK (keep_copies IS NULL OR keep_copies >= 0),  -- per branch; NULL = keep all
  is_writable     INTEGER NOT NULL DEFAULT 1 CHECK (is_writable IN (0, 1)),
  is_deletable    INTEGER NOT NULL DEFAULT 1 CHECK (is_deletable IN (0, 1)),
  change_count    INTEGER NOT NULL DEFAULT 0,                           -- any change to this row
  created_at      INTEGER NOT NULL,                                     -- Unix ms, UTC
  updated_at      INTEGER NOT NULL,                                     -- last content change (head moved)
  changed_at      INTEGER NOT NULL,                                     -- last change of name, parent, role, flags or deleted_at
  deleted_at      INTEGER,                                              -- soft delete: set on the deleted node only
  CHECK ((type = 'root') = (parent_id IS NULL)),
  CHECK (type = 'root'
         OR (typeof(name) = 'text' AND name_mac IS NULL
             AND length(CAST(name AS BLOB)) BETWEEN 1 AND 255
             AND instr(name, '/') = 0
             AND name NOT GLOB ('*[' || char(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
                                        17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 127) || ']*')
             AND instr(name, char(0)) = 0
             AND name NOT IN ('.', '..'))
         OR (typeof(name) = 'blob' AND name_mac IS NOT NULL AND length(name_mac) = 32)),
  CHECK (type <> 'root' OR (typeof(name) = 'text' AND name = '')),
  CHECK (type = 'file' OR (head_version_id IS NULL AND keep_copies IS 0)),
  CHECK (type <> 'root' OR deleted_at IS NULL)
) STRICT;

CREATE UNIQUE INDEX nodes_one_root    ON nodes(type) WHERE type = 'root';
CREATE UNIQUE INDEX nodes_unique_name ON nodes(parent_id, coalesce(name_mac, name)) WHERE deleted_at IS NULL;
CREATE INDEX        nodes_trash       ON nodes(deleted_at) WHERE deleted_at IS NOT NULL;

-- The version tree of every file. Versions are immutable except for deleted_at.
CREATE TABLE versions (
  id          BLOB    PRIMARY KEY CHECK (length(id) = 16),              -- UUIDv7
  node_id     BLOB    NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
  parent_id   BLOB    REFERENCES versions(id),                          -- NULL = first version; changes when pruning or merging
  version     TEXT    NOT NULL CHECK (                                  -- generated: '1', '2', '2.1.1', …
                        length(version) <= 255
                        AND version GLOB '[1-9]*'
                        AND version NOT GLOB '*[^0-9.]*'
                        AND version NOT GLOB '*..*'
                        AND version NOT GLOB '*.0*'
                        AND version NOT GLOB '*.'),
  blob_hash   BLOB    NOT NULL REFERENCES blobs(hash),
  media_type  TEXT    NOT NULL,                                         -- per version: an avatar may go from JPEG to PNG
  comment     ANY CHECK (comment IS NULL OR typeof(comment) IN ('text', 'blob')),        -- optional; BLOB = sealed
  created_by  ANY CHECK (created_by IS NULL OR typeof(created_by) IN ('text', 'blob')),  -- optional, e.g. 'Jane Doe <jane@example.com>'
  created_at  INTEGER NOT NULL,
  deleted_at  INTEGER,                                                  -- soft delete of a single version
  UNIQUE (node_id, version)
) STRICT;

CREATE INDEX versions_node   ON versions(node_id, created_at);
CREATE INDEX versions_parent ON versions(parent_id);
CREATE INDEX versions_blob   ON versions(blob_hash);

-- Content, stored once per distinct content. The bytes are in blob_chunks.
CREATE TABLE blobs (
  hash        BLOB    PRIMARY KEY CHECK (length(hash) = 32),            -- SHA-256 of the plain bytes; keyed (HMAC) if sealed
  size        INTEGER NOT NULL CHECK (size >= 0),                       -- plain, uncompressed size
  compression TEXT    CHECK (compression IN ('deflate')),               -- NULL = stored raw; per chunk, applied before sealing
  encryption  TEXT    CHECK (encryption IN ('xchacha20poly1305'))       -- NULL = not sealed; each chunk sealed on its own
) STRICT;

-- A blob's bytes in order: chunks of meta.chunk_size plain bytes, the last one shorter.
-- Empty content has no chunks. Readers accept any chunk size up to 64 MiB.
CREATE TABLE blob_chunks (
  blob_hash BLOB    NOT NULL REFERENCES blobs(hash) ON DELETE CASCADE,
  seq       INTEGER NOT NULL CHECK (seq >= 0),                          -- 0, 1, 2, … without gaps
  size      INTEGER NOT NULL CHECK (size BETWEEN 1 AND 67108864),       -- plain, uncompressed size of this chunk
  data      BLOB    NOT NULL,
  PRIMARY KEY (blob_hash, seq)
) STRICT;

-- Free-form properties per node (app extensions without schema changes).
CREATE TABLE node_properties (
  node_id BLOB NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
  key     TEXT NOT NULL,
  value   ANY,
  PRIMARY KEY (node_id, key)
) STRICT, WITHOUT ROWID;

-- Previews for file managers and apps. The root's previews stand for the whole container.
CREATE TABLE previews (
  id         INTEGER PRIMARY KEY,
  node_id    BLOB    NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
  max_px     INTEGER NOT NULL CHECK (max_px BETWEEN 16 AND 4096),       -- longest side
  media_type TEXT    NOT NULL CHECK (media_type IN ('image/png', 'image/jpeg', 'image/webp')),
  encryption TEXT    CHECK (encryption IN ('xchacha20poly1305')),       -- MUST be sealed if the node's content is
  data       BLOB    NOT NULL,
  created_at INTEGER NOT NULL,
  UNIQUE (node_id, max_px)
) STRICT;

-- Field encryption: data keys, each wrapped once per password or app key.
CREATE TABLE encryption_keys (
  id          BLOB    PRIMARY KEY CHECK (length(id) = 16),              -- this wrapping
  key_id      BLOB    NOT NULL CHECK (length(key_id) = 16),             -- the data key it unlocks
  kdf         TEXT    NOT NULL CHECK (kdf IN ('argon2id', 'raw')),      -- password or app-supplied 256-bit key
  kdf_params  TEXT    CHECK (kdf_params IS NULL OR json_valid(kdf_params)),  -- salt, memory, passes, lanes
  wrapped_key BLOB    NOT NULL,                                         -- data key sealed with the key-encryption key
  label       TEXT,                                                     -- e.g. 'user password', 'app key'
  created_at  INTEGER NOT NULL,
  CHECK ((kdf = 'argon2id') = (kdf_params IS NOT NULL))
) STRICT;

CREATE INDEX encryption_keys_key ON encryption_keys(key_id);

-- Signatures over single versions or over the whole container.
CREATE TABLE signatures (
  id          BLOB    PRIMARY KEY CHECK (length(id) = 16),              -- UUIDv7
  scope       TEXT    NOT NULL CHECK (scope IN ('version', 'container')),
  version_id  BLOB    REFERENCES versions(id) ON DELETE CASCADE,        -- scope 'version' only
  scheme      TEXT    NOT NULL CHECK (scheme IN ('ed25519', 'cms')),
  signer      TEXT,                                                     -- display name
  public_key  BLOB,                                                     -- ed25519: 32 bytes; cms: in the signature
  payload     BLOB    NOT NULL,                                         -- the exact signed bytes (RFC 8785 JSON)
  signature   BLOB    NOT NULL,                                         -- ed25519: 64 bytes; cms: detached SignedData (DER)
  created_at  INTEGER NOT NULL,
  CHECK ((scope = 'version') = (version_id IS NOT NULL)),
  CHECK (scheme <> 'ed25519' OR (public_key IS NOT NULL AND length(public_key) = 32 AND length(signature) = 64))
) STRICT;

CREATE INDEX signatures_version ON signatures(version_id);

-- IDs of hard-deleted nodes and versions, so a merge cannot bring them back.
CREATE TABLE tombstones (
  id         BLOB    PRIMARY KEY CHECK (length(id) = 16),
  kind       TEXT    NOT NULL CHECK (kind IN ('node', 'version'))
) STRICT, WITHOUT ROWID;

-- Parents must be live folders (or the root). No cycles.
CREATE TRIGGER nodes_parent_insert BEFORE INSERT ON nodes
WHEN NEW.parent_id IS NOT NULL
BEGIN
  SELECT RAISE(ABORT, 'node was hard-deleted before')
  WHERE EXISTS (SELECT 1 FROM tombstones WHERE id = NEW.id);
  SELECT RAISE(ABORT, 'parent must be a folder or the root')
  WHERE (SELECT type FROM nodes WHERE id = NEW.parent_id) NOT IN ('root', 'folder');
  SELECT RAISE(ABORT, 'parent is in the trash')
  WHERE EXISTS (
    WITH RECURSIVE up(id) AS (
      SELECT NEW.parent_id
      UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
    )
    SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL
  );
END;

CREATE TRIGGER nodes_parent_update BEFORE UPDATE OF parent_id ON nodes
WHEN NEW.parent_id IS NOT NULL
BEGIN
  SELECT RAISE(ABORT, 'parent must be a folder or the root')
  WHERE (SELECT type FROM nodes WHERE id = NEW.parent_id) NOT IN ('root', 'folder');
  SELECT RAISE(ABORT, 'move would create a cycle')
  WHERE EXISTS (
    WITH RECURSIVE up(id) AS (
      SELECT NEW.parent_id
      UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
    )
    SELECT 1 FROM up WHERE id = NEW.id
  );
  SELECT RAISE(ABORT, 'parent is in the trash')
  WHERE EXISTS (
    WITH RECURSIVE up(id) AS (
      SELECT NEW.parent_id
      UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
    )
    SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL
  );
END;

-- is_writable = 0: the content is frozen (no new version, no head change, no version deletion).
CREATE TRIGGER versions_insert_check BEFORE INSERT ON versions
BEGIN
  SELECT RAISE(ABORT, 'version was hard-deleted before')
  WHERE EXISTS (SELECT 1 FROM tombstones WHERE id = NEW.id);
  SELECT RAISE(ABORT, 'versions belong to files only')
  WHERE (SELECT type FROM nodes WHERE id = NEW.node_id) IS NOT 'file';
  SELECT RAISE(ABORT, 'file is not writable')
  WHERE (SELECT is_writable FROM nodes WHERE id = NEW.node_id) = 0;
  SELECT RAISE(ABORT, 'parent version belongs to another file')
  WHERE NEW.parent_id IS NOT NULL
    AND (SELECT node_id FROM versions WHERE id = NEW.parent_id) IS NOT NEW.node_id;
  SELECT RAISE(ABORT, 'file is in the trash')
  WHERE EXISTS (
    WITH RECURSIVE up(id) AS (
      SELECT NEW.node_id
      UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
    )
    SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL
  );
END;

CREATE TRIGGER versions_immutable BEFORE UPDATE OF id, node_id, version, blob_hash, media_type,
                                                   comment, created_by, created_at ON versions
BEGIN
  SELECT RAISE(ABORT, 'versions are immutable');
END;

CREATE TRIGGER versions_soft_delete BEFORE UPDATE OF deleted_at ON versions
WHEN NEW.deleted_at IS NOT NULL
BEGIN
  SELECT RAISE(ABORT, 'file is not writable')
  WHERE (SELECT is_writable FROM nodes WHERE id = NEW.node_id) = 0;
  SELECT RAISE(ABORT, 'cannot delete the current version')
  WHERE (SELECT head_version_id FROM nodes WHERE id = NEW.node_id) = NEW.id;
END;

CREATE TRIGGER nodes_head_check BEFORE UPDATE OF head_version_id ON nodes
BEGIN
  SELECT RAISE(ABORT, 'file is not writable')
  WHERE OLD.is_writable = 0 AND NEW.is_writable = 0
    AND NEW.head_version_id IS NOT OLD.head_version_id;
  SELECT RAISE(ABORT, 'head version must be a live version of this file')
  WHERE NEW.head_version_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM versions
                    WHERE id = NEW.head_version_id AND node_id = NEW.id AND deleted_at IS NULL);
END;

-- is_deletable = 0: no soft or hard delete of the node, also not through a folder above it.
CREATE TRIGGER nodes_soft_delete BEFORE UPDATE OF deleted_at ON nodes
WHEN NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL
BEGIN
  SELECT RAISE(ABORT, 'node or something inside it is not deletable')
  WHERE EXISTS (
    WITH RECURSIVE down(id) AS (
      SELECT NEW.id
      UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id
    )
    SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0
  );
END;

CREATE TRIGGER nodes_hard_delete BEFORE DELETE ON nodes
WHEN OLD.is_deletable = 0
BEGIN
  SELECT RAISE(ABORT, 'node is not deletable');
END;

CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes
BEGIN
  INSERT OR REPLACE INTO tombstones VALUES (OLD.id, 'node');
END;

CREATE TRIGGER versions_tombstone AFTER DELETE ON versions
BEGIN
  INSERT OR REPLACE INTO tombstones VALUES (OLD.id, 'version');
END;

-- Everything that is not deleted, directly or through a folder above it,
-- with its path and, for files, the current version.
CREATE VIEW live_nodes AS
WITH RECURSIVE tree(id, path, depth) AS (
  SELECT id, '', 0 FROM nodes WHERE type = 'root'
  UNION ALL
  SELECT n.id,
         CASE WHEN t.depth = 0 THEN '' ELSE t.path || '/' END
           || CASE typeof(n.name) WHEN 'text' THEN n.name ELSE '{' || lower(hex(n.id)) || '}' END,
         t.depth + 1
  FROM nodes n JOIN tree t ON n.parent_id = t.id
  WHERE n.deleted_at IS NULL
)
SELECT n.*, tree.path, tree.depth,
       v.version, v.media_type, b.size, v.created_by AS updated_by
FROM tree
JOIN nodes n ON n.id = tree.id
LEFT JOIN versions v ON v.id = n.head_version_id
LEFT JOIN blobs b    ON b.hash = v.blob_hash;

-- The trash: nodes that were soft-deleted themselves (not their contents).
CREATE VIEW trash AS
SELECT * FROM nodes WHERE deleted_at IS NOT NULL;

-- Branch tips: live versions without live children.
CREATE VIEW version_tips AS
SELECT v.* FROM versions v
WHERE v.deleted_at IS NULL
  AND NOT EXISTS (SELECT 1 FROM versions c WHERE c.parent_id = v.id AND c.deleted_at IS NULL);
```
<!-- schema:end -->
