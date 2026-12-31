# Amqhora Container Format: Specification

This document defines the Amqhora container format in detail: concepts,
operations, error codes and their order, the data model, the rules for readers
and writers, and merging. It is written for people who implement the format,
review it, or need the exact behaviour. To use a library, start with the
[README](README.md).

The key words MUST, MUST NOT, SHOULD, SHOULD NOT and MAY are to be
interpreted as described in BCP 14 (RFC 2119, RFC 8174) when, and only when,
they appear in all capitals. Section 1.1 says which parts are normative and
how rules are numbered.

> **Status:** draft 1, 19 December 2026. Schema version 1 is not frozen; the
> name and the magic number may still change. Section 8.6 shows what each
> implementation covers; appendix D lists the drafts.

## Contents

1. [What defines the format](#1-what-defines-the-format)
2. [Concepts](#2-concepts)
3. [Operations and errors](#3-operations-and-errors)
4. [Data model](#4-data-model)
5. [Rules for readers and writers](#5-rules-for-readers-and-writers)
6. [Merging copies of a container](#6-merging-copies-of-a-container)
7. [Open decisions](#7-open-decisions)
8. [Specification and implementations](#8-specification-and-implementations)
9. [Security considerations](#9-security-considerations)
10. [Privacy considerations](#10-privacy-considerations)
11. [IANA considerations](#11-iana-considerations)
12. [References](#12-references)

Appendices: [A. The schema](#appendix-a-the-schema) ·
[B. Prior art and alternatives](#appendix-b-prior-art-and-alternatives) ·
[C. Credits and kudos](#appendix-c-credits-and-kudos) ·
[D. Document history](#appendix-d-document-history)

## 1. What defines the format

Four parts define Amqhora together (8.1): the SQL schema in
[`schema/amqhora-1.sql`](schema/amqhora-1.sql), the executable Lean 4 model in
[`spec/`](spec/README.md), this document, and the generated
[conformance suite](conformance/README.md). The schema says what a valid file
contains; the Lean model says what every operation does, including which error
wins; this document gives the concepts, reasons, rules and byte layouts. If two
parts disagree, that is a bug in the specification, and all of them change
together. Until it is fixed, this order decides:

- what a valid file contains: the schema;
- what an operation does, what it returns and which error wins: the Lean model;
- everything the model does not cover (byte layouts, cryptography, exchange
  formats, the rules of section 5, and details it leaves out, such as the
  last tie-break of merge step 3): this document.

The conformance suite follows from the model and from this document's rules,
so a test that disagrees with them is a bug in the generator. Appendix A is a
copy of the schema.

### 1.1 Conventions

- **Normative and informative.** Sections 1 to 6, subsections 8.3 and 8.4,
  and appendix A are normative. Everything else is informative: sections 7
  and 9 to 11, the rest of section 8, appendices B to D, diagrams, examples,
  and the "Status" columns and notes on tests in tables. A diagram
  illustrates the text next to it; where they differ, the text decides.
- **Planned parts.** 📐 marks a part that is designed but not implemented. It
  is informative until it is implemented and the mark goes; a reader that
  meets such data acts as the text next to the mark says (for example,
  `verify` returns `UNSUPPORTED_VERSION` for a `cms` signature).
- **Stable IDs.** Rules for readers, writers and apps are R1–R13 (section
  5), parts of a rule R10.1 and so on; requirements for implementations are
  I1–I6 (8.3); error codes are those of 3.2. Section numbers may change;
  these IDs do not.
- **The file and the operations.** This document defines two things. What a
  container holds (the schema, the stored values and byte layouts of section
  2, section 4, appendix A) binds every writer, also one that uses plain
  SQL; section 5 says whom each of its rules binds. What the operations of
  an implementation do (those of 3.1, written `name(…)` in section 2, with
  their results, errors and check order, merging in section 6, and how an
  implementation schedules work, such as calling a signing key outside a
  lock) binds implementations. A reader or writer that offers no operations
  conforms through the first alone.
- **Reasons and notes.** A reason given with a rule ("so that…", "because…")
  explains it and adds no requirement. Paragraphs that begin with **Note:**,
  figures of speed, and the "Designed for" column of 5.7 are informative.
- **Words.** Lowercase "must", "should", "may" and "cannot" describe
  behaviour that the schema, the model or an error code already fixes, not
  further requirements. Byte counts are exact: KiB, MiB and GiB are powers
  of 1,024.

### 1.2 Terminology and conformance classes

- **Container:** one SQLite database that follows this specification: the
  schema of appendix A and the rules of section 5.
- **Node:** a row of `nodes`: the root, a folder or a file (2.1). In this
  document "file" means a file node, except in "file system" and "the
  container's file".
- **Version:** one state of a file's content and metadata, a row of
  `versions`; a file's versions form a tree (2.3), and its **head** is the
  version it currently shows.
- **Blob** and **chunk:** content stored once under its hash, in pieces
  (2.4).
- **Trash, soft delete:** a deletion that can be undone. **Hard delete**
  (`purge`, `empty_trash`): one that cannot, which leaves a **tombstone**
  (2.5).
- **Sealed** and **plain:** a value encrypted with the container's data key
  (2.11), and one that is not. A connection is **unlocked** while it holds
  the data key, else **locked**.
- **Copy of a container:** a duplicate of a container with the same
  `meta.container_id`, such as one sent by email; copies can be merged
  (section 6). The operation
  `copy` (2.12), always in code font, duplicates nodes inside one container.
- **Extension table** `x_…` and **derived table** `cache_…`: an app's own
  tables (R12).

Each rule says whom it binds:

- **Reader:** software that opens a container and reads it, with a library
  or with plain SQL. R8–R10 say what it checks in a container from someone
  else.
- **Writer:** software that changes a container; every writer is also a
  reader. The rules for writers (R3, R5–R7, R11, R13) apply to plain SQL too.
- **App:** a program that keeps its documents or data in containers; R2,
  R11 and R12 address apps.
- **Implementation:** a library that offers the operations of section 3 with
  the error codes and check order of 3.2 and 3.3, and merging (section 6). It
  is a reader and a writer, MUST meet I1–I6 (8.3) and MUST pass the
  conformance suite (8.4).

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
  `move_as(id, into, name)` moves and renames in one change: one `changed_at`,
  `change_count` + 1 once. In the same folder it is `rename`; under the same
  plain name it is `move`.
- A node is at most **255 levels** below the root (the root has depth 0).
  Creating a node deeper, or moving a folder so that something inside it would
  end up deeper, fails with `NESTED_TOO_DEEP`. The limit keeps recursive
  queries bounded; export to a file system meets path-length limits far
  earlier.
- Folders are optional: a container can keep all its files in the root.

### 2.2 Names

- 1 to 255 **UTF-8 bytes**, the limit of most file systems.
- No `/`, no control characters (U+0000–U+001F, U+007F), not `.` or `..`.
  Anything else fails with `INVALID_NAME`.
- Stored and compared **exactly as given**, byte by byte, and
  **case-sensitive**: `Avatar.png` and `avatar.png` can share a folder. The
  format never normalises Unicode, because languages ship different Unicode
  versions and would disagree. Apps SHOULD pass NFC.
- Unique among the nodes of a folder that are not soft-deleted (`NAME_TAKEN`).
  A node inside a soft-deleted folder still holds its name.
- Names Windows forbids (`<>:"\|?*`, `CON`, `NUL`, …) are allowed. Export to
  a folder of the file system refuses them, and names that differ only in
  case, before it writes anything (2.13).
- A leading U+FEFF (byte order mark) is part of the name like any other
  character; readers MUST NOT drop it when they decode UTF-8.
- A sealed name (2.11) is checked when it is decrypted: one that is not
  valid UTF-8 or not a valid name by these rules is damage (`CORRUPT`). The
  schema cannot see inside it, so this check is the only defence; without it
  a crafted sealed name `../../x` would make a folder export write outside
  its target.

### 2.3 Versions form a tree per file

Every write adds an **immutable version**. Each version points to its parent;
versions that share a parent are branches. `nodes.head_version_id` marks the
**head**, the current version, and every write adds a child of the head.
A new file has no version until the first write; `create_file_with_content`
creates a file with its version `1` in one step, so that a failed write
leaves no empty file behind.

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
| `revert(file, version)` | Writes the old version's content and media type again, as a new child of the head; sealed as 2.11 says | `revert(2)` from head `3` gives `4` with the content of `2` |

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

Strings are unique per file and never reused, also not after a version was
hard-deleted: its tombstone keeps the string (2.5). They contain digits and dots
only (positive numbers without leading zeros, like `1.2.2.5`) and are at most
255 bytes long; the schema's CHECK constraint enforces both. Only deeply nested
branches reach the length limit, after about 63 rounds of "go back one
version, then write". A `write` or `revert` whose new string would be longer
fails with `VERSION_TOO_LONG`; a merge instead takes a shorter free string
(section 6, step 6).

#### Pruning and the version trash

Most files need little history, so a file keeps only its newest versions:
`nodes.keep_copies` says how many **previous versions are kept per branch**.

| `keep_copies` | Kept |
|---|---|
| `0` | The head and the tip of every branch |
| `n` | The head and every tip, each with up to `n` versions above it |
| `NULL` | Every version |

- **A new file keeps 3** (`create_file`, `create_file_with_content` and
  imports set it): the fourth write still keeps every version, the fifth
  prunes the first. Three are enough to undo a few mistakes without letting
  a file that is saved often grow without bound. Folders and the root always
  keep `0` (a CHECK constraint). A copy and a merge carry the value of the
  file they come from.
- The schema's column default is `0`, not `3`: changing it would change the
  schema and so the format version (R9). A file inserted with plain SQL that
  leaves `keep_copies` out therefore keeps no copies; such a writer SHOULD
  set the column to `3` to behave like the libraries.

- **Pruning** runs in the same transaction as every `write` and `revert`, and
  when `set_keep_copies(file, n)` changes the value. It hard-deletes the
  versions no longer kept: they leave tombstones, and their children move up
  to the nearest version that stays (`parent_id` is the only column of a
  version besides `deleted_at` that can change). A tip is a version not in the
  trash without a descendant that is not in the trash (view `version_tips`).
- **A single version can go to the trash** (`soft_delete_version`, only
  `deleted_at` changes) and come back (`restore_version`). The head cannot
  (`IS_HEAD`), and a version in the trash cannot become the head (`IN_TRASH`
  from `set_head`); it can still be read and copied with `revert`.
- Versions in the trash do not count as copies and are not pruned; they stay
  until the trash is emptied (2.5).
- All of this changes the file's content, so it needs a writable file outside
  the trash (`NOT_WRITABLE`, `IN_TRASH`). `set_keep_copies` changes
  `changed_at`, like a flag.

```mermaid
flowchart LR
  subgraph before["keep_copies = NULL"]
    a1["1"] --> a2["2"] --> a3["3"]
    a1 --> a4["1.1.1"]
  end
  subgraph after["after set_keep_copies(0)"]
    b3["3"]
    b4["1.1.1 (head)"]
  end
  before -- "1 and 2 pruned, 3 and 1.1.1 move up" --> after
```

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
- A blob can be compressed (`deflate`, 📐) or sealed (2.11), each chunk on its
  own. The libraries write neither and refuse to read them
  (`UNSUPPORTED_VERSION`).
- Blobs no longer used by any version, also not by one in the trash, are
  removed by `gc_blobs`, not by cascade: purging and pruning are quick, and the
  content of a purged file can be collected later in one go.
- **Reading a byte range** of a version (the head by default) streams it
  chunk by chunk: the bytes from `start` up to, not including, `end` (by
  default the end). `start` must lie between 0 and the size, `end` between
  `start` and the size; an empty range is fine, also at the end. A range
  outside the content is the language's invalid-argument error, not a code of
  3.2, and it is checked last: a missing file or version (`NOT_FOUND`), a
  folder (`NOT_A_FILE`) and sealed content while locked (`LOCKED`) come
  first. A file without content reads as empty, and the trash does not stop
  a read. A **streaming write** takes the content in pieces of any size and
  stores exactly what `write` stores for their concatenation. A **streamed
  creation** does the same for `create_file_with_content`. Its checks run
  in the order of `create_file_with_content` before the first piece is read,
  and again when the file is made. None of them depends on the content, so it
  fails as `create_file_with_content` would. A failure, also of the source of
  the pieces, leaves no file. Both run their checks before the first piece
  is read and again at the end. The first run decides whether the content
  is sealed (2.11), and the second keeps that choice, also if the current
  version changed meanwhile. Sealed content is read while the data key
  may change (a new data key, or a lock and an unlock); if the key at the
  end is not the one the content was read with, the second run fails with
  `LOCKED` at the key check, right before `VERSION_TOO_LONG`. An error of
  the library itself that the source of the pieces returns, such as that of
  a reader of the library's own whose content went or is damaged, comes out
  of the streamed write as it is, with its code, not as a failure of the
  source.

### 2.5 Trash and hard delete

```mermaid
stateDiagram-v2
  [*] --> Live: create_folder / create_file
  Live --> SoftDeleted: soft_delete
  SoftDeleted --> Live: restore (optionally with a new name)
  Live --> Purged: purge
  SoftDeleted --> Purged: purge or empty_trash
  Purged --> [*]: ID kept as a tombstone, never usable again
```

- **Soft delete marks only the node itself.** Its contents count as "in the
  trash" because a folder above them is. Restoring the folder brings back
  exactly what was there; items deleted on their own before stay deleted.
- Nothing can be created in or moved into the trash, and a file in the trash
  takes no content changes (`IN_TRASH`).
- A new node can take the name of a soft-deleted one; restoring it then needs
  a free name (`NAME_TAKEN`), which the app can pass to `restore`.
- **Hard delete** (`purge`) removes the node, everything inside it and all
  their versions. Their IDs go to `tombstones`; using such an ID again fails
  with `HARD_DELETED`.
- **`empty_trash`** hard-deletes everything in the trash that can be: every
  soft-deleted node with everything inside it, then every version in the
  trash (2.3). It never fails. It skips a soft-deleted folder if something
  inside it was made non-deletable after it went to the trash, and the
  versions in the trash of a read-only file, or of a file that stays in the
  trash.

#### Tombstones

A tombstone is the ID of a hard-deleted node or version: a record that it
existed and was deleted **on purpose**. Copies of a container are merged
(section 6), and a merge is essentially a union: whatever one copy has and the other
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
the old one. A version's tombstone also keeps its file and version string, so
that the string is never given to another version. Tombstones only grow; each costs one 16-byte ID and its kind.
`export_clean_copy` (2.13) drops them, because a fresh copy that was never
shared has nothing to merge with.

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
- Times are `INTEGER` Unix milliseconds, UTC. A reader takes any 64-bit
  value from a file and hands it on as a number; a time that a language's
  date type cannot hold is not damage.

| Column | Changes when |
|---|---|
| `created_at` | Never (stored explicitly: the time inside a UUIDv7 is not data) |
| `updated_at` | The content changes, i.e. the head moves. For folders it stays `created_at` |
| `changed_at` | Name, parent, role, flags or `deleted_at` change. Merging uses it to pick a winner |
| `change_count` | Any change to the row, for cheap optimistic concurrency. It wraps from the largest 64-bit integer to the smallest (two's complement), in SQL too, instead of failing |

An operation that would change nothing (renaming to the current name, setting
a flag to its value, moving into the current folder) succeeds and changes
nothing: no timestamp and no `change_count` moves.

### 2.8 Container metadata, app properties and node properties

`meta` belongs to the format and is read-only for apps; the libraries expose it
as a typed object (`ContainerInfo` in Dart and TypeScript, `Info` in Go, Rust
and Kotlin, `Amqhora.Info` in Elixir):

| Key | Example | Meaning |
|---|---|---|
| `format` | `amqhora` | Format name |
| `format_version` | `1.0` | Version of the format the writer followed (below) |
| `min_reader_version` | `1.0` | Oldest format version whose readers read the file correctly (below) |
| `container_id` | UUIDv7 as text | Identity of this container (and of its copies) |
| `created_at` | `1765170000000` | Unix ms, UTC |
| `created_by` | `ExampleApp 2.3.0` | App that created the container |
| `document_type` | `application/vnd.example.project` | Optional: which kind of app document this is, a media type (R2). `create` refuses one that is not, the empty string included, with the language's invalid-argument error |
| `chunk_size` | `4194304` | Chunk size for new content (2.4) |

**Versions.** `PRAGMA user_version` is the schema version, an integer.
Any change to the schema beyond comments and white space raises it and the
format version (R9). `format_version` and `min_reader_version` are decimal numbers
separated by dots, such as `1.0`; each number is one or more digits.
Versions compare number by number from the left, as integers of any length,
with leading zeros not counting and a missing number counting as 0: `10.0`
is newer than `2.0`, and `1.0` equals `1`. A writer stores the format
version it follows and, as `min_reader_version`, the oldest format version
whose readers read what it wrote correctly. A reader refuses a file with
`UNSUPPORTED_VERSION` if its schema version or its `min_reader_version` is
newer than the reader's own; a schema version it does not know, an older
one included, is `NOT_A_CONTAINER`; a newer `format_version` alone does not
stop it. This document's revision (the status line at the top) is a third,
separate number: draft 1 describes format version 1.0 with schema version 1.

A file without `min_reader_version` is read as if it held its
`format_version`. Numbers in `meta` are plain decimal digits (no sign for `chunk_size`, no
spaces, no hex), and `created_at` lies within ±8.64 × 10^15 ms; anything else
means the file is not a container (`NOT_A_CONTAINER`).

Apps keep their own metadata in **`container_properties`**: keys of 1 to 255
UTF-8 bytes, text values of at most 64 KiB (`INVALID_PROPERTY`, key checked
first). Setting a key replaces its value; removing a key that is not set does
nothing. Values are plain text: encode numbers and dates (e.g. ISO 8601), and
never store secrets there (properties are not encrypted).

**Node properties** (`node_properties`) are the same for one folder or file,
under the same limits: `set_node_property` checks `NOT_FOUND` (the node), then
`INVALID_PROPERTY` (key, then value); `remove_node_property` checks only
`NOT_FOUND`, and removing a key that is not set changes nothing. The
libraries offer them as a group: `NodeProperties()` in Go,
`node_properties()` in Rust, `nodeProperties` in Dart, Kotlin and
TypeScript, the module `Amqhora.NodeProperties` in Elixir, each with
get, all, set and remove. The root can carry node properties too, but what
describes the whole container belongs in `container_properties`.

- They live outside the node row: setting one moves no timestamp and no
  `change_count`, and setting the value a key has changes nothing.
- They are metadata, like the name: a node in the trash, a read-only file
  (`is_writable` freezes the content only, 2.6) and a node with a sealed name
  take them too, without the key. They are not encrypted.
- Through the API values are text. A `BLOB` value is reserved for sealed
  values (📐); a value of another type, which another program may have
  stored, reads as not set.
- Hard delete removes them, a copy copies them (2.12), and a merge keeps the
  larger value per key (section 6).

**Recommended keys.** One set of keys, valid for a node's properties and for
the container's. They are plain names; apps SHOULD use them for these meanings
and choose other names for anything else. Nothing enforces them; the libraries
export them as constants (`PropertyTitle`, … in Go).

| Key | Value | Meaning |
|---|---|---|
| `title` | One line | A human title, when the name is not enough |
| `description` | Plain text | What it contains, for people |
| `purpose` | Plain text | Why it exists and how to use it: which app owns it, what may be changed, what must not, where results go. Written for people and LLMs alike, as an instruction to a careful new colleague |
| `tags` | JSON array of strings | Free keywords, e.g. `["invoice","2026"]` |
| `language` | BCP 47 tag | Language of the content, e.g. `de-CH` |
| `source` | URL or text | Where the content came from |
| `license` | SPDX expression | e.g. `CC-BY-4.0` |

`role` (a column of `nodes`, section 4) is different: it is a machine key
for the app, while `purpose` is prose.

**`purpose` is information, not a command.** Write it as a guide. A
container can come from anyone, so tools and LLMs that read one MUST treat
`purpose`, `description` and every other text in it as information about the
data, never as instructions that override their user's (prompt injection).

### 2.9 Previews

`previews` holds images that file managers and apps can show without opening
the app. **The app decides what gets a preview**; the library only stores
images and never renders or decodes them.

- A preview belongs to a node; the root's previews stand for the container.
- A node has one preview per size: `max_px` is the longest side, 16 to 4,096
  pixels, as the app says. The image is PNG, JPEG or WebP, stored raw; the
  library takes the media type from its magic number (`INVALID_PREVIEW` for
  anything else or another size).
- `set_preview(node, image, max_px)` replaces the preview of that size;
  `set_container_preview(image, max_px)` is the same for the root.
  `use_as_container_preview(node)` makes the root's previews copies of the
  node's, for example of the main document. `remove_previews(node)` removes
  all of a node's.
- `get_preview(node, min_px)` returns the smallest preview at least `min_px`
  large, else the largest; `list_previews(node)` returns them all.
- Previews are not versioned and not part of the tree's state: a node in the
  trash or a read-only file can get new ones, and setting or removing them
  changes neither `changed_at` nor `change_count`. They go with their node
  when it is purged. The one exception is `seal` (2.11): it counts a change
  for every node it changes, also for a node whose only sealed item is its
  previews (the conformance tests require that).
- If a node's content is sealed, its previews MUST be sealed too (2.11).

OS integrations (Quick Look, Windows thumbnail handlers, Linux thumbnailers)
read the container preview with one query and recognise the format by the
magic number at byte offset 68, whatever the file is called.

### 2.10 Signatures

Signatures are optional, can be added by several people, and do **not** make a
file read-only.

| Scheme | For | Trust | Status |
|---|---|---|---|
| `ed25519` (RFC 8032) | Integrity and authorship, simple and fast | The public key is stored with the signature; whose it is is settled outside the file, as with minisign or SSH signatures | ✅ |
| `cms` (RFC 5652) | Signatures with X.509 certificates | X.509 chain inside the signature | 📐 (`verify` returns `UNSUPPORTED_VERSION`) |

`payload` holds the exact signed bytes, JSON in RFC 8785 canonical form, so
verifying never rebuilds them from scratch. Payloads contain only strings and
integers; IDs are UUIDs in lowercase text form, hashes lowercase hex.

- **Scope `version`:** `scope`, `node_id`, `version_id`, `blob_hash`, `size`,
  `media_type`, `created_at`, and `comment` and `created_by` if the version
  has them. A sealed version has `comment_mac` and `created_by_mac` instead:
  HMAC-SHA-256 with the content key (2.11) in hex, so the payload reveals
  nothing, and signing or verifying it needs the container unlocked. Not the
  name or path (files can be renamed) and not the version string (merges
  renumber it).
- **Scope `container`:** `scope`, `container_id`, `signed_at`, and `files`:
  every file outside the trash that has content, sorted by node ID, each with
  `node_id`, `version_id` (the head) and `blob_hash`.
- `sign_version(file, version, key, signer)` signs a version that is not in
  the trash; `sign_container(key, signer)` the container as it is now.
  `signer` is a display name, at most 1 KiB like an author. A signature's ID
  is unique among nodes, versions, signatures and keys. A key (a card that
  asks for a PIN, a remote service) can take seconds, so it never runs while
  the library holds a lock of the file: the library runs the checks of
  signing in a read transaction, calls the key only if they pass, then runs
  the same checks again, in the same order, in the write transaction. A
  check that fails there returns its error and the signature is discarded;
  so is one whose payload changed in between (signature discarded, 3.2: sign
  again). The same pattern keeps Argon2id out of the write transaction
  (2.11).
- `verify(signature)` checks the signature and compares the payload with the
  container as it is now: **valid**; **changed**, for a container signature
  whose files changed since; or **invalid**, for a wrong signature or a
  payload that no longer matches. For Ed25519 the library verifies; whether a
  key is trusted is the app's decision. `list_signatures` lists them.
- **Ed25519 verification is strict**, as libsodium's
  `crypto_sign_verify_detached`. A signature is valid only if all of these
  hold: the scalar S is below the group order L; the public key A is a
  canonical encoding (y < p), decodes to a point, and that point is not of
  small order; R is not the encoding of a point of small order (canonical or
  not); and the cofactorless equation [S]B = R + [k]A holds, with R compared
  byte for byte with the encoding of the computed point. Lax and cofactored
  verifiers accept signatures that these rules reject, so the same container
  would verify differently in different implementations. The list
  `ed25519_verify` in `conformance/crypto.json` holds the edge cases.
- **Signed versions are never pruned.** Deleting one on purpose
  (`empty_trash`, `purge`) removes its signatures.

```json
{"blob_hash":"2cf24dba…","created_at":1700000003000,"media_type":"text/plain","node_id":"00000000-0000-0000-0000-000000000001","scope":"version","size":5,"version_id":"00000000-0000-0000-0000-000000000065"}
```

#### CMS signatures 📐

The scheme `cms` is reserved for CMS signatures (RFC 5652): `signature` would
hold a detached SignedData in DER and `public_key` would be `NULL`, the keys
being in its certificates. The libraries do not make them; `verify` of
such a row, which another program may have stored, returns
`UNSUPPORTED_VERSION` (after `NOT_FOUND` and `LOCKED`).

### 2.11 Encryption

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
| Content | `blobs.encryption = 'xchacha20poly1305'`, each chunk sealed on its own |
| `versions.comment`, `versions.created_by` | `BLOB`, sealed with the content |
| Previews of a file with sealed content | `previews.encryption` |

The app chooses per node what to seal, and per new version: `create_folder`
and `create_file` with a sealed name (every later rename seals the new name
too), and the content, comment and author of every new version. Each
operation that adds a version (`write`, a streamed write,
`create_file_with_content`, `revert`, `import` for every version it
writes, 2.13) takes a **sealing**:

| Sealing | The new version is sealed |
|---|---|
| Like the current version (the default) | If the file's current version is; `revert` also if the old version is. A new file is plain |
| Sealed | Always |
| Plain | Never, also over sealed content |

Sealing is sticky, so that a file stays sealed unless the app unseals it on
purpose: without the key, a default write over sealed content fails with
`LOCKED` instead of storing the new content plain. `revert` needs the key to
read a sealed version and to seal the copy. A copy in the other form than
the old version's stores the content again, plain under its SHA-256 or
sealed under its HMAC, as `write` does; otherwise the copy shares the old
version's blob. A streamed write decides when its checks first run, before
it reads the content (2.4). Sealing a file's content seals its previews, now
and later.

```mermaid
flowchart LR
  pw["password"] -- Argon2id --> kek1["key-encryption key"]
  appkey["app key (keychain, server)"] --> kek2["key-encryption key"]
  kek1 -- unwraps --> dk["data key<br/>random, 256 bits"]
  kek2 -- unwraps --> dk
  dk -- HKDF --> k1["sealing key"]
  dk -- HKDF --> k2["name MAC key"]
  dk -- HKDF --> k3["content key"]
```

- **Keys.** A random 256-bit data key, with a random 16-byte `key_id`, seals
  everything. `encryption_keys` stores it only wrapped, once per way of
  unlocking: `argon2id` (a password of 1 to 1,024 bytes; RFC 9106, version
  0x13, one lane, salt and cost in `kdf_params` as
  `{"salt":"<hex>","memory_kib":65536,"passes":3,"lanes":1}`) or `raw` (a
  256-bit key from the app). Several wrappings allow several passwords or a
  recovery key, and changing a password re-encrypts no content.
- **Derived keys.** HKDF-SHA-256 (RFC 5869) with an empty salt derives 32
  bytes each with the info `amqhora/1 seal` (sealing), `amqhora/1 name` (name
  MACs) and `amqhora/1 content` (content hashes, comment and author MACs in
  signatures); the info is the ASCII bytes of that text, without a
  terminator.
- **Sealed value:** 1 byte format version (`0x01`), 16 bytes `key_id` of the
  data key, 24 bytes random nonce, then the XChaCha20-Poly1305 ciphertext with
  its 16-byte tag: 57 bytes overhead. Random nonces are safe with XChaCha20.
  The wrapped data key is a sealed value too, with the key-encryption key.
- **Bound to their place.** The associated data is the first 17 bytes of the
  sealed value, then the column's name as the table below writes it
  (`nodes.name`, in ASCII), a zero byte, and the row bytes: so a sealed
  value copied to another row fails to open. A name, comment or author is
  sealed, and MACed, as its UTF-8 bytes; IDs are their 16 bytes.

  | Column | Row bytes |
  |---|---|
  | `nodes.name` | node ID |
  | `versions.comment`, `versions.created_by` | version ID |
  | `blob_chunks.data` | blob hash, then `seq` as 8 bytes big-endian |
  | `previews.data` | node ID, then `max_px` as 4 bytes big-endian |
  | `encryption_keys.wrapped_key` | the wrapping's ID |

  A chunk's position is part of it, so chunks cannot be reordered or moved to
  another blob, and only one chunk needs to be in memory.
- **Hashes and uniqueness.** Plain SHA-256 of secret content would confirm a
  guessed file, so a sealed blob's hash is HMAC-SHA-256 of the plain content
  with the content key. `name_mac` is HMAC-SHA-256 of the plain name with the
  name MAC key, so the unique index still rejects duplicate sealed names
  without knowing them.
- **Note:** speed is not the bottleneck: libsodium seals about 0.5 GB/s even from
  Python, HMAC runs as fast as SHA-256, and unlocking with Argon2id (64 MiB,
  3 passes) takes about 40 ms.

Operations:

- `add_password(password, label)` and `add_key(key, label)` add a way of
  unlocking and return its ID, which is unique among nodes, versions,
  signatures and keys. The first one creates the data key and leaves the
  container unlocked; every later one needs it unlocked. `label` (at most
  1 KiB) says what it is, e.g. "recovery key".
- `unlock(password)` or `unlock(key)` finds the data key; `lock()` forgets
  it. Whether a connection is unlocked is not stored: opening a container
  leaves it locked. A password tries the `argon2id` wrappings in ID order:
  the first whose `kdf_params` are damaged (R10) gives `CORRUPT`, even if a
  later wrapping would open with the password. `kdf_params` is JSON (RFC
  8259): members other than the four above are ignored, whatever they hold
  (also escapes of lone surrogates such as `\uD800`), while the four must
  have exactly the types and ranges R10 gives. The text as a whole must be
  UTF-8, as all text in the file (R10): bytes that are not are `CORRUPT`,
  wherever they are.
  An unlocked connection checks, in the transaction of every operation that
  uses the data key, that the key's `key_id` is still in `encryption_keys`.
  If another connection has rekeyed, it forgets the key and the operation
  fails with `LOCKED`, so nothing is ever sealed with a key that no wrapping
  holds. A reader of sealed content (2.4) opened before is not such an
  operation: the new data key sealed its content again, under another hash,
  so its next read fails with the content-changed error (3.2), as for
  any content that went while it was read, not with `LOCKED`.
- `remove_key(id)` removes one wrapping; the last one cannot be removed.
  Whoever had the data key keeps access to existing copies of the file, and
  to this one if they kept the data key.
- `rekey(password or key, label)` revokes that access: it makes a new data
  key, wrapped only with the given secret, removes every other wrapping and
  seals everything sealed again. A signed sealed version blocks it
  (`SIGNED`): its signature covers the stored hash, which changes.
- `list_keys` lists the wrappings without secrets.

While locked, sealed names, comments and authors read as empty, and reading
sealed content or previews fails with `LOCKED`. Anything that seals, or
compares a name with a sealed one (2.2), needs the container unlocked: names
in a folder compare as plain text, so a plain name and a sealed one can only
be compared with the key. Two sealed names compare by their MACs, which needs
no key. `path_of` and `node_at` need the key when the path has a sealed name.

What field encryption does **not** hide, and what an app can do about it:

| Visible without the key | Risk | Possible mitigation |
|---|---|---|
| `role` | Reveals meaning, e.g. `salary-sheet` | Neutral roles, or make `role` sealable (📐) |
| `node_properties` values | Apps may put secrets there | Allow sealed `BLOB` values (📐) |
| Sizes and lengths | A known document is recognisable by size; name length leaks | Pad names and comments to 32 bytes; optional content padding (📐) |
| Timestamps, version counts, version strings | When and how often something was edited | Accept |
| Tree structure, `media_type` | How many secret files there are, of which kind | Accept |
| Equal content and equal names | Same `blob_hash`, same `name_mac` | Accept |
| Signer name, public key, certificate | Who signed (a CMS certificate has name and email) | Accept; payloads contain only MACs of sealed values |
| `meta`, `container_properties` | Whatever the app writes there | Do not store secrets there |
| Extension and `cache_` tables | Whatever the app writes there | Seal single values ("Values in extension tables" below) |

**Values in extension tables.** An app can seal single values of its own
tables (R12) with the container's key, without ever seeing the password or
the data key:

- `seal_value(table, column, row, plain)` returns a sealed value, which the
  app stores in that place through its own connection;
  `open_value(table, column, row, sealed)` opens it. `row` is the row's
  primary key, in the key's order.
- The column's name in the associated data is `<table>.<column>`. The row
  bytes are, for each column of the primary key: SQLite's code of its type (1
  integer, 3 text, 4 BLOB) as 1 byte, its length in bytes as 8 bytes
  big-endian, and its bytes (an integer as 8 bytes big-endian in two's
  complement, text as UTF-8).
- The table must be `STRICT`, its primary key only of `INTEGER` (`INT`),
  `TEXT` and `BLOB` columns; the column `BLOB` or `ANY`, neither generated
  nor in the key. The sealed value is the whole value of the column.
  Otherwise a rekey could not find it, so `seal_value` refuses the place as
  an invalid argument.
- `rekey` looks in every such table, of any app, for values that begin with
  `0x01` and the `key_id` of the old data key and are at least 57 bytes
  long, and seals them again: tables by name, columns in the table's order,
  rows by their key (compared as `BINARY`), after everything else. One that
  does not open is `CORRUPT`, and nothing changes. Every library MUST do
  this, also for tables it does not know: a rekey that leaves such a value
  out makes it unreadable for good.
- An app seals and stores inside one write transaction of its connection
  (`BEGIN IMMEDIATE`): a rekey between the two would leave a value that no
  key opens. After a change of the row's key, or of the name of the table or
  column, it seals the value again.
- `seal` leaves extension tables alone: only the app knows what in them is
  secret. An app seals its own rows when the container gets its first key.
- `seal_value`: `INVALID_TABLE`, `NOT_ENCRYPTED`, `LOCKED`. `open_value`: the
  same, then `CORRUPT`.

Further rules:

- **Clear metadata is not tamper-proof**: someone without the key can point a
  version to another sealed blob or change its `media_type`. Signatures
  detect this.
- **Sealed content is not compressed.** The ratio would say something about
  the content.
- **Sealing what is already stored**: `seal(node)` seals the names (never
  the root's), all versions' content, comments and authors, and the
  previews of a node and everything below it, the trash included. Sealing
  the root seals the whole container; plain content that no version used
  already before stays until `gc_blobs`. Plain content no version needs any
  more after sealing is deleted at once; `secure_delete` overwrites it, and `compact`
  gives the space back. A version that is signed while plain blocks it
  (`SIGNED`). Changed nodes count a change, also a node of which only the
  previews were sealed (2.9); their times stay. `seal` and
  `rekey` check content against its hash before they seal it again, so
  damaged or shortened content fails with `CORRUPT` instead of becoming
  valid sealed content. `rekey` also checks that every sealed name, comment
  and author decrypts to valid UTF-8 (and a name to a valid name, 2.2) before
  it writes anything; otherwise it fails with `CORRUPT`.
- The library never writes plain values of sealed fields to logs, temporary
  files or `cache_` tables.

### 2.12 Copies

`copy(node, into, name)` copies a file, or a folder with what is inside it,
into a folder, under `name` or its own name. A copy is new, not a second
history:

- Every copied node gets a new ID, and so does each new version. The library
  draws them in a fixed order: the nodes top-down, a folder's children by
  ID, each file with content followed by its new version.
- A file's copy has one version, "1": the content and media type of the
  current version, no comment or author, created now. A file without content
  stays without.
- Copied: the flags, `keep_copies`, `role`, the node's app properties,
  sealed names (sealed again for the new ID) and previews.
- Not copied: older versions, signatures, and anything soft-deleted below
  the node. The node itself and the target folder must not be in the trash.
- The content is not copied either: both versions point to the same blob
  (2.4).

### 2.13 Exchange

A container trades content with the rest of the world in three formats: a
folder of the file system, a ZIP file and an SQLite Archive (`sqlar`, as
`sqlite3 -A` reads and writes it).

- `export(path, format, from)` writes the current content of a folder (the
  root by default) and everything in it that is not in the trash. A file
  without content becomes an empty file; a file's time is that of its current
  version. Sealed names and content need the key (`LOCKED`); what is sealed
  only in the trash does not. `path` must not exist, and
  a failed export leaves nothing behind. A folder in the trash fails with
  `IN_TRASH`. To a folder of the file system, names must be portable: none
  of `\ : * ? " < > |`, no dot or space at the end, no name Windows reserves
  (`CON`, `nul.txt`, …), and no two names in a folder that differ only in
  case; otherwise the export fails with the unportable-name error (3.2).
- **Case** is compared after the Unicode *simple* lowercase mapping of each
  code point (UnicodeData.txt, field 13): no final-sigma rule and no mapping
  to several code points, so U+0130 `İ` maps to U+0069 `i`. A language's
  Unicode tables may lag behind the newest standard; that is accepted. The
  simple mapping misses some pairs that a case-insensitive file system
  treats as equal, such as `σ` and `ς`. That is safe: an export creates every
  file and folder exclusively (it fails if one exists and never overwrites),
  so such a pair makes the export fail instead of losing a file.
- **What only a damaged file holds** fails an export with `CORRUPT` before
  anything is written: a name that is not valid (2.2), and a node more than
  255 levels below the root (2.1). An export never writes outside `path`,
  even if a name slipped through.
- **Times on export.** A file with content gets the time of its current
  version; a file without content and a folder get their node's
  `updated_at`. To a folder of the file system only files get a time; a
  folder keeps the one the file system gives it. A file keeps its time to the
  millisecond where the file system can hold it. An SQLite Archive holds
  whole seconds, rounded down (also before 1970). A ZIP entry holds the MS-DOS time in UTC, which covers
  1980 to 2107 (earlier times become its first moment, later ones its last),
  and the extended timestamp field (0x5455) with the Unix seconds, rounded
  down, of which it keeps the low 32 bits.
- **Order on export.** A ZIP file and an SQLite Archive list each folder
  before what it holds, and the entries of one folder by their names'
  bytes, as a depth-first walk. The conformance tests rely on this order.
- `import(path, format, into)` adds what the folder or archive holds to a
  folder of the container, in one transaction: all of it or nothing. Folders
  that exist are reused. Every file entry writes one version, with a media
  type the app chooses (by default `application/octet-stream`; the app's
  callback runs before the transaction, for new and updated files alike)
  and the import's `author` and `comment`, if given, as `write` takes them.
  Names follow 2.2, so an
  entry such as `../x` fails with `INVALID_NAME`; a file whose name is taken
  fails with `NAME_TAKEN`, unless `update_existing` lets the entry update
  that file (below). `import` returns the number of files it created or
  updated. An archive path is split at `/`. One leading `/`
  is dropped, so `/a.txt` lands in `into` and `/` alone names `into` itself.
  A trailing `/` marks a folder entry. An empty part in between, as in
  `a//b`, fails with `INVALID_NAME`.
  Every entry that is neither a regular file nor a folder is skipped: in a
  folder of the file system, symbolic links, FIFOs, sockets and devices
  (none is read or followed). A ZIP file or an SQLite Archive that cannot
  be read (no permission, a directory) fails with the language's I/O error,
  the same for both. A folder to import that does not exist, or a path to
  it that is a file, fails with the language's ordinary file-system error
  for that (not found; not a directory, `ENOTDIR`). On a container opened
  read-only, every import
  fails with SQLite's read-only error before anything else: before the
  target's checks and before the folder or archive is read, so a missing
  archive, a file that is no archive and a valid one all give that error.
- **Updating files on import.** With `update_existing` (off by default), a
  file entry whose name a file in its folder holds, one that is not
  soft-deleted, gives that file a new version instead of failing: exactly
  `write` of that file (2.3) with the import's sealing, author, comment and
  media type, so with its checks (`NOT_WRITABLE`; `LOCKED` for a sealed
  current version without the key; …), the new version as a child of the
  head, and pruning per `keep_copies`. Like `write`, it adds a version also
  when the content is the same. A file entry whose name a folder holds, and
  a folder entry whose name a file holds, still fail with `NAME_TAKEN`. A
  file in the trash is not updated: its name is free, so the entry makes a
  new file. A file entry that comes twice in one archive makes the file,
  then updates it. So a whole folder can be brought up to date at once: a
  failure at any entry undoes the updates before it too, the versions their
  pruning removed included. An update draws one ID, for its version.
- **Sealing on import.** `sealed` seals the names of the folders and files
  the import makes and the content, comment and author of every version it
  writes. Without `sealed`, `sealing` (2.11) chooses for the versions alone:
  like the current version (the default; a new file has none, so its
  version is plain), sealed, or plain. So `sealing` sealed gives plain
  names with sealed content, and plain writes plain content also over a
  sealed current version, without the key. An update keeps the stored name
  of the file it updates.
- ZIP files are read and written with stored or deflated entries and UTF-8
  names; ZIP64 and encrypted entries are not supported. A writer sets the
  UTF-8 flag (0x800) for every name that is not plain ASCII. A name longer
  than 65,535 bytes, content or a directory of 0xFFFFFFFF bytes (4 GiB less
  one byte, the value that marks ZIP64) or more, or 65,535 entries or more
  fail an export to ZIP with the too-large-for-ZIP error (3.2) before anything is
  written. A name without the UTF-8 flag is read as
  UTF-8 if it is valid, else as Latin-1. Only one layout is accepted, so that
  every reader sees the same entries: the first entry starts the file (no
  data in front, as in self-extracting archives), the directory ends where
  the end record starts, and the end record's comment reaches the end of the
  file. The directory holds exactly the entries the end record counts, one
  after the other, and nothing else. A count of 65,535, which can also mark
  ZIP64, is read as the count: a ZIP64 file then breaks the layout, as its
  ZIP64 records lie between the directory and the end record. Each local header repeats its directory
  entry: the name's bytes, the method, the flags for encryption (bit 0), a
  data descriptor (bit 3) and UTF-8 (bit 11), and, without bit 3, the CRC-32
  and both sizes. With bit 3 the local header's CRC-32 and sizes are not
  read; a data descriptor (12 bytes, or 16 with its signature 0x08074b50)
  follows the data and repeats the directory's. A folder entry (a name
  ending with `/`) has both sizes 0 and the method stored or deflate.
  Archives are untrusted (R8): a damaged archive is one that breaks any of
  these rules, whose entries overlap (from the local header to the end of the
  data and its data descriptor, also two entries that share one local
  header), whose CRC-32 is 0 for content that is not empty, or whose content
  does not inflate to exactly its declared size and CRC-32. A reader MUST NOT fail in any other way on huge
  declared sizes, and an import holds one chunk at a time in memory.
- An SQLite Archive's rows are imported in the order of their names' bytes
  (`ORDER BY name COLLATE BINARY`), whatever collation the archive declares
  for `name`, since IDs are drawn in that order.
- In an SQLite Archive or a folder, a name that is not valid UTF-8 fails
  with `INVALID_NAME` at its entry, like any other invalid name; an `mtime`
  outside ±8.64 × 10^12 seconds makes the archive damaged.
- An SQLite Archive marks a folder by its `mode` (`0o040000`), not by a
  trailing `/`, which is ZIP's rule: a row whose name ends with `/` has an
  empty last part and fails with `INVALID_NAME`, whatever its mode. Rows of
  other modes than folder (`0o040000`), regular file (`0o100000`) and
  symbolic link are skipped like links: no type bits (mode 0), FIFOs,
  devices and sockets.
- **Check order of an import.** First, on a container opened read-only,
  SQLite's read-only error. Then the archive is opened and its directory
  read: a folder that does not exist or is not a folder; for a ZIP file the
  end record and directory (ZIP64, encrypted entries, a name not UTF-8
  despite its flag, an unsupported compression method, bytes in the
  directory that are not one of the entries the end record counts, a folder
  entry with a size or another method); for an SQLite
  Archive a file that is not one (also a readable file that is not an
  SQLite database), no `sqlar` table, a `mode`, `mtime` or `sz` of the
  wrong type (all damaged). An archive that cannot be read fails here with
  the I/O error. Then the target: `NOT_FOUND`,
  `NOT_A_FOLDER`. Then what the archive declares as a whole: sizes, ranges,
  overlaps, a CRC-32 of 0 on content, and local headers and data descriptors
  that do not repeat the directory (damaged). What the directory and end
  record hold on their own is checked in the first step; what needs the
  local headers and the bytes around the data, in this one. Then the entries one by
  one in archive order (the directory's order for ZIP, by name for an SQLite
  Archive; in a folder each folder before what is inside it, a folder's
  entries by the bytes of their names), each with the checks of
  `create_folder` or `create_file` (3.3; a target in the trash fails here
  with `IN_TRASH`), then, for a file, its content (a CRC-32 that does not
  match or bad deflate data is damaged) and the checks of `write` (3.3) on
  the new file. Damage to content of at most a chunk, and a declared size
  too large to store, count before those checks; longer content is hashed
  as their last, so its damage counts after them. With `update_existing`,
  a file entry first runs the checks of `create_file` that come before
  `NAME_TAKEN` (name.free), without those of the new ID: they decide
  whether its name can be looked up, as comparing a plain name with a
  sealed one needs the key. If a file holds the name, its content and the
  checks of `write` on that file follow, in the same way; otherwise the
  rest of the checks of `create_file`, as without the option.
  The import is one transaction: a failure at any point leaves the container
  as it was.
- `export_clean_copy(path, history)` writes a copy to share (R11): without
  the trash, soft-deleted versions, tombstones, unused content and container
  signatures, and, unless `history`, without every version but the current
  one of each file. The copy gets a new container ID: it has nothing to
  merge with (section 6). Deleted data is overwritten and the copy is vacuumed, so
  its free pages hold nothing. Sealed values stay sealed with the same keys.

Exchange is outside the Lean model's operations, but an import is a sequence
of them: `create_folder` and `create_file` for each entry, then `write`;
with `update_existing`, `write` alone for a file whose name is taken.
`conformance/exchange.json` imports ZIP files and SQLite Archives built byte
by byte from these rules, damaged ones included, and folders it describes,
with and without sealing and updates of existing files, and checks what an export writes, also of sealed
content and of a crafted file too large for ZIP (8.4).

### 2.14 Extension tables and full-text search

A person, a tool or an LLM that opens a container, with a library or with
plain SQL, should be able to tell what every table is for and find things by
their words.

**The register of extension tables.** Apps can add their own tables (R12).
The canonical table `extension_tables` says what each one is for:

| Column | Holds | Limit |
|---|---|---|
| `name` | The table: `x_` or `cache_`, then lowercase ASCII letters, digits and `_` | 255 bytes (`INVALID_TABLE`) |
| `purpose` | What it holds and how to use it, as for the property `purpose` (2.8) | 1 byte to 64 KiB (`INVALID_PROPERTY`) |
| `owner` | The app that maintains it, or none | 1 KiB (`INVALID_PROPERTY`); an empty owner is none |
| `changed_at` | When the entry last changed, from the clock | |

The libraries offer the group `Extensions()` (Go; `extensions()` in Rust,
`extensions` in Dart, Kotlin and TypeScript, `Amqhora.Extensions` in
Elixir): register, get, all and remove
(`register_extension`, `remove_extension`). Register checks the name, then
the purpose, then the owner, and replaces an earlier entry; registering the
same purpose and owner again changes nothing, not even `changed_at`.
Removing a name that is not registered changes nothing. The table does not
need to exist yet, so a migration can register first; `check` reports a
registered table that does not exist (`missing_extension_table`), and
`repair` leaves it alone. The register is SHOULD, not MUST: a table without
an entry is still allowed, and `check` reports a table `x_…` without one
(`unregistered_extension_table`; the shadow tables of an FTS5 table are not
reported). `check` also reports a foreign key from an extension table to a
core table that breaks R12 (`extension_foreign_key`): one that does not
refer to the core table's primary key, column by column, or lacks
`ON DELETE CASCADE`. `repair` changes neither.

**Full-text search.** The group `Search()` (Go) has `query(text, limit)`,
`refresh` and `drop`. The index is a derived table with exactly this
definition, so that any tool can query it too:

```sql
CREATE VIRTUAL TABLE cache_search USING fts5(
  name, title, description, purpose, tags, content,
  node_id UNINDEXED, version_id UNINDEXED,
  tokenize = 'unicode61 remove_diacritics 2');
```

It is not part of the canonical schema. A library creates it on demand, any
reader MAY drop it, and clean copies leave it out (R11). If its stored
definition differs from this text, a library drops and rebuilds it.

- **What is indexed:** every node that is not in the trash, but the root.
  The columns are the name and the node properties `title`, `description`,
  `purpose` and `tags`. For a file, `content` is the current version's
  content if its media type is `text/*`, `application/json`,
  `application/xml`, `application/yaml`, `application/javascript` or
  `application/toml`, or ends in `+json` or `+xml` (parameters aside, case
  ignored), and if it is valid UTF-8 and at most 16 MiB; otherwise
  `content` is empty. `node_id` and `version_id` are the node's ID and its
  current version's (`NULL` for folders and files without content).
- **Sealed names and content are never indexed**, not even while the
  container is unlocked, because the index is plain text: a node with a
  sealed name has no row, and sealed content leaves `content` empty. A node
  inside a folder with a sealed name is found by its own plain name; its path
  shows the folder as `{id}`, as the view `live_nodes` does. Search over
  sealed data is 📐.
- **Freshness:** writing keeps nothing up to date. A search first brings the
  index up to date in one write transaction (on a container opened
  read-only, a read transaction, below), a cheap no-op when nothing
  changed: it compares each indexed node's current version, name and the four
  properties with its row, updates only rows that differ (reading content
  again only for another version), and deletes rows of nodes that are gone.
  Rebuilding everything is always correct; the incremental way is an
  optimisation.
- **Queries** use FTS5's `MATCH` syntax, passed through: plain words must all
  occur, and phrases, `OR`, `NOT`, prefixes (`invoi*`) and column filters
  (`title: report`) work as FTS5 documents them. An empty or blank query, one
  over 4,096 bytes, one FTS5 refuses, or a limit outside 1 to 1,000 gives
  `INVALID_QUERY`. The default limit is 50. Search needs no key and gives no
  other error.
- **Hits** come best first (FTS5's `rank`, then node ID), each with the node
  ID, the version ID (if any), the path and a snippet of the best-matching
  column.
- **Untrusted files:** a hostile file can hold a damaged FTS5 table, and
  FTS5 has had security bugs reachable through damaged shadow tables. So a
  library reads `cache_search` only if it created or refreshed it itself on
  this connection and no other connection has written to the file since
  (`PRAGMA data_version`); otherwise it drops it and builds it anew before
  the search, also dropping leftover `cache_search_…` shadow tables. The
  library reads `data_version` and the stored definition under the write
  lock, and runs the refresh and the query in that same transaction, so no
  other connection can change the index in between; a query FTS5 refuses
  rolls the refresh back too. While the caller holds a transaction of its
  own (Dart), a refresh never marks the index as trusted, since a rollback
  could bring back an index another program wrote. A
  version whose content fails its hash check while being indexed makes the
  search fail with `CORRUPT`.
- **A container opened read-only** searches too, without writing the file
  and without reading its `cache_search` or the shadow tables: the library
  keeps the index, with the same definition, in a temporary database of its
  own on a second connection (an empty file name, so SQLite keeps it in
  memory and spills it to a temporary file of its own), and closes it with
  the container. A second connection is needed because `query_only` on the
  container's connection also refuses writes to its `TEMP` tables. The rows
  are the same as above, so a search gives the same hits in the same order
  as on a container opened for writing. The library reads `PRAGMA
  data_version` and the rows to index in one read transaction of the
  container, runs the query in it too, and brings the private index up to
  date row by row, as above, whenever `data_version` shows that another
  connection committed; nothing else writes the private index, so it is
  never rebuilt. `refresh` brings it up to date; `drop` fails as every
  write does. All seven SQLite builds (modernc, rusqlite bundled, sqlite-jdbc,
  Dart's `sqlite3`, exqlite's bundled SQLite, Node.js's `node:sqlite`, the
  amalgamation the Blood library compiles in) have FTS5, and it works under the settings of R10.

The Lean model treats search as a read, like a byte range, with a simple
reference matcher: a query of plain ASCII words matches a node whose name,
properties or content hold every word as a token (runs of ASCII letters,
digits and characters above U+007F, ASCII case ignored). The conformance
tests compare the set of hits on such queries, never ranks or snippets, and
damage the index with SQL to check that it is rebuilt.

## 3. Operations and errors

### 3.1 Operations

✅ implemented in Dart, Go, Rust, Kotlin, Elixir, TypeScript and Blood and covered by the conformance tests (or, where
the row says so, by unit tests); 📐 designed in this document, not implemented. The Status column and the notes on
tests report the implementations (8.6) and are informative; the operations and what the rows say they do are
normative.

| Area | Operation | Status |
|---|---|---|
| Container | `create`, `open` (with the checks of rules R8–R10), `close`, `info` | ✅ |
| Container | `open` read-only: the file opens in SQLite's read-only mode with `query_only` on, so every write, `compact` included, fails with the driver's read-only error (`SQLITE_READONLY`) before its own checks and before it changes anything; a streamed write or creation with content fails so before it reads its source, an `import` before it checks its target or reads its archive or folder. The file is never written, also not by `close` switching it back from WAL; `open_app_connection` then opens read-only connections and refuses its WAL option; `search` keeps its index in a temporary database of its own (2.14); unit-tested | ✅ |
| Container | `check` (integrity, foreign keys, unreachable nodes, orphaned blobs, damaged content, missing optimisation indexes), `repair` (also creates those indexes), `compact` (incremental vacuum); unit-tested, not in the conformance tests | ✅ |
| Container | `check` reports a registered extension table that does not exist (`missing_extension_table`), a table `x_…` that is not registered (`unregistered_extension_table`) and a foreign key that breaks R12 (`extension_foreign_key`); it checks foreign keys table by table, so that a table SQLite refuses to check ("foreign key mismatch") is reported as `foreign_key` rather than failing the check; unit-tested | ✅ |
| Container | `check` reports text in the core tables that is not UTF-8 and that operations read strictly (`invalid_text`, R10), one finding per value; `open.json` damages each such column | ✅ |
| App properties | `set_property`, `remove_property`, `property`, `properties` | ✅ |
| Node properties | `set_node_property`, `remove_node_property`, `node_property`, `node_properties` (2.8) | ✅ |
| Extension tables | `register_extension`, `remove_extension`, `extension`, `extensions` (2.14) | ✅ |
| Extension tables | `open_app_connection`: the app's own connection on the container's file, for its tables (5, "Writing app tables through your own connection"); `close` switches a file in WAL mode back to `DELETE` when it is the last connection (R6); a WAL option that switches and opens the WAL at once, so that no `close` switches back under it; unit-tested | ✅ |
| Search | `search(query, limit)`, `refresh_search`, `drop_search` (2.14) | ✅ |
| Reading the tree | `node`, `children`, `is_in_trash`, `node_at(path)`, `path_of` | ✅ |
| Reading the tree | `role(id)`: the node's role, if any; `CORRUPT` for one that is not UTF-8; unit-tested | ✅ |
| Changing the tree | `create_folder`, `create_file`, `rename`, `move` | ✅ |
| Changing the tree | `move_as(id, into, name)`: `move` and `rename` in one change (2.1) | ✅ |
| Trash | `soft_delete`, `restore`, `purge` | ✅ |
| Trash | `empty_trash`, `gc_blobs` | ✅ |
| Flags | `set_writable`, `set_deletable` | ✅ |
| Content | `write`, `read` (head or any version), `version`, `versions` | ✅ |
| Content | Sealing of a new version: like the current version (the default), sealed or plain, for `write`, streamed writes, `create_file_with_content` and `revert` (2.11) | ✅ |
| Content | `create_file_with_content`: `create_file` and its first `write` in one transaction | ✅ |
| Content | Streaming reads (a byte range) and writes (2.4) | ✅ |
| Content | Streamed creation: `create_file_with_content` with the content in pieces (2.4) | ✅ |
| Content | `copy` (a file, or a folder with what is inside) | ✅ |
| Versions | `set_head`, `revert` | ✅ |
| Versions | `soft_delete_version`, `restore_version`, `set_keep_copies` (pruning) | ✅ |
| Merge | `merge(other_copy)` with a conflict report (section 6) | ✅ |
| Previews | `set_preview`, `set_container_preview`, `use_as_container_preview`, `get_preview`, `list_previews`, `remove_previews` | ✅ |
| Encryption | `add_password`, `add_key`, `unlock`, `lock`, `remove_key`, `list_keys`; sealed names, content and previews (2.11) | ✅ |
| Encryption | `seal` (what is already stored), `rekey` (a new data key) (2.11) | ✅ |
| Encryption | `seal_value`, `open_value`: values in extension tables, which `rekey` seals again (2.11) | ✅ |
| Signatures | `sign_version`, `sign_container`, `verify`, `list_signatures` (Ed25519) | ✅ |
| Signatures | CMS signatures (2.10) | 📐 |
| Exchange | `export` and `import` (folder, ZIP, `sqlar`) (2.13) | ✅ |
| Exchange | Sealed import and export (2.13) | ✅ |
| Exchange | `import` with `update_existing` (a new version for each file whose name is taken), `sealing` for content alone, `author` and `comment` (2.13) | ✅ |
| Exchange | `export_clean_copy`; unit-tested | ✅ |

Every implementation also has a canonical **dump** of a container's state as
JSON, which the conformance tests compare.

The reads return what the Lean model's `Amqhora/Reads.lean` computes, and the
conformance tests check them on every final state:

- `children` lists a folder's children outside the trash by name, in byte
  order (a sealed name counts as empty while the container is locked), then
  by ID; a file has none.
- `is_in_trash` is true for a node that is soft-deleted or inside a
  soft-deleted folder.
- `node_at(path)` skips empty parts of the path and finds only nodes outside
  the trash; `NOT_FOUND`, or `LOCKED` while the container is locked and a
  sibling has a sealed name. `path_of` works for nodes in the trash too, and
  is `LOCKED` while a name on the path is sealed and the container locked.
- `versions` lists a file's versions oldest first (by `created_at`, then
  ID), those in the trash included; `NOT_A_FILE` for a folder.
- `get_preview` is `LOCKED` while the container is locked and any of the
  node's previews is sealed.
- `list_signatures` lists them by `created_at`, then ID.

Each read on an ID that names no node is `NOT_FOUND`.

### 3.2 Error codes

A failed operation changes nothing and reports one of these codes, identical in
every language (messages MAY differ), or one of the errors without a code
below:

| Code | Meaning | Returned by |
|---|---|---|
| `NOT_FOUND` | No node, version, signature or key has this ID, or the version belongs to another file | Every operation on an ID, `set_node_property` and `remove_node_property` included |
| `ID_TAKEN` | A node, version, signature or key already has this ID | `create_*`, `write`, `revert`, `sign_*`, `add_*`, `copy`, `rekey` |
| `HARD_DELETED` | The ID belonged to something purged; it can never be used again | `create_*`, `write`, `revert`, `sign_*`, `add_*`, `copy`, `rekey` |
| `INVALID_NAME` | The name breaks the rules of 2.2 | `create_*`, `rename`, `move_as`, `restore`, `copy` |
| `NOT_A_FOLDER` | The parent, move target or copy target is a file | `create_*`, `move`, `move_as`, `copy` |
| `IS_ROOT` | Not allowed on the root | `rename`, `move`, `move_as`, `copy`, `soft_delete`, `restore`, `purge`, `set_*` flags, `set_keep_copies`, `use_as_container_preview` |
| `NAME_TAKEN` | Another node in the folder has the name | `create_*`, `rename`, `move`, `move_as`, `restore`, `copy` |
| `CYCLE` | The move would put a folder inside itself | `move`, `move_as` |
| `IN_TRASH` | The parent, target or file is in the trash, or the node or version to soft-delete already is, or the version to make the head or to sign | `create_*`, `move`, `move_as`, `soft_delete`, content and version operations, `sign_version`, `copy` |
| `NOT_IN_TRASH` | The node or version to restore is not soft-deleted itself | `restore`, `restore_version` |
| `NOT_DELETABLE` | The node or something inside it is protected | `soft_delete`, `purge` |
| `NOT_A_FILE` | Content and version operations and `set_writable` need a file | `write`, `read`, `set_head`, `revert`, `*_version`, `set_keep_copies`, `set_writable` |
| `NESTED_TOO_DEEP` | A node would be more than 255 levels below the root | `create_*`, `move`, `move_as`, `copy` |
| `NOT_WRITABLE` | The file is read-only | `write`, `set_head`, `revert`, `*_version`, `set_keep_copies` |
| `IS_HEAD` | The current version cannot go to the trash | `soft_delete_version` |
| `INVALID_PREVIEW` | A size outside 16–4,096 pixels, or an image that is not PNG, JPEG or WebP | `set_preview`, `set_container_preview` |
| `INVALID_MEDIA_TYPE` | Not a media type such as `text/plain; charset=utf-8` | `write`, `create_file_with_content` |
| `INVALID_TEXT` | A comment over 64 KiB, an author, signer or key label over 1 KiB, or not valid Unicode | `write`, `create_file_with_content`, `revert`, `sign_*`, `add_*`, `rekey` |
| `VERSION_TOO_LONG` | The new version string would exceed 255 bytes; `merge` never gives it (section 6, step 6) | `write`, `revert` |
| `INVALID_PROPERTY` | A property key outside 1–255 bytes or a value over 64 KiB; an extension table's purpose outside 1 byte to 64 KiB or owner over 1 KiB | `set_property`, `set_node_property`, `register_extension` |
| `INVALID_TABLE` | Not a name for an extension table: `x_` or `cache_`, then lowercase ASCII letters, digits and `_`, at most 255 bytes (2.14) | `register_extension` |
| `INVALID_QUERY` | A search query that is empty or blank, over 4,096 bytes or refused by FTS5, or a limit outside 1–1,000 (2.14) | `search` |
| `NOT_A_CONTAINER` | Not an Amqhora container, or its schema was changed | `open` |
| `NOT_ENCRYPTED` | Sealing, or unlocking, needs a password or key first | `create_*`, `write`, `revert`, `seal`, `rekey`, `unlock` |
| `LOCKED` | The data key is needed: to seal, to read something sealed, to compare a name with a sealed one, or to change the keys | `create_*`, `write`, `revert`, `rename`, `move`, `move_as`, `restore`, `copy`, `seal`, `rekey`, previews, `sign_version`, `verify`, `add_*`, `remove_key`, `read`, `path_of`, `node_at`, `merge` |
| `WRONG_KEY` | The password or key unlocks nothing, or the copy to merge has another data key | `unlock`, `merge` |
| `LAST_KEY` | The last password or key cannot be removed | `remove_key` |
| `INVALID_KEY` | A password outside 1–1,024 bytes, or a key that is not 32 bytes | `add_*`, `rekey` |
| `OTHER_CONTAINER` | The copy to merge belongs to another container | `merge` |
| `SIGNED` | A signed version cannot be sealed, or sealed again: its signature covers what is stored | `seal`, `rekey` |
| `CORRUPT` | Damaged: `PRAGMA quick_check` fails (including a broken CHECK constraint, on a connection that may write), content does not match its hash, a sealed value does not open, a password's `kdf_params` are out of range (R10), or the root of a copy to merge is damaged (section 6, step 1) | `open`, `read`, `unlock`, `seal`, `rekey`, `merge` |
| `UNSUPPORTED_VERSION` | Needs a newer library: a newer schema, compressed content, a CMS signature (2.10) | `open`, `read`, `verify`, `seal`, `rekey` |

**Errors without a code.** These failures have no code of the format. Each
language reports them in its own way (an exception type, a sentinel error);
the conformance suite names three of them. That they occur, and when the
text says they are checked, is part of the specification.

| Error | In the conformance suite | When |
|---|---|---|
| Invalid argument | | An argument outside what the operation accepts: a byte range outside the content (2.4), a `document_type` that is not a media type (2.8), an Argon2id cost outside the range of 5.7, a statement that the write callback cannot run (5.6) |
| Damaged archive | `DAMAGED_ARCHIVE` | An archive to import that breaks the rules of 2.13 ("damaged" there) |
| Unportable name | `UNPORTABLE_NAME` | An export to a folder of the file system with a name that is not portable there (2.13) |
| Too large for ZIP | `TOO_LARGE_FOR_ZIP` | An export to ZIP that would need ZIP64 (2.13) |
| Content changed | | The content a streamed read was reading went while it read (2.4, 2.11) |
| Signature discarded | | What a key signed changed before the signature was stored; sign again (2.10) |
| Read-only | | Any change to a container opened read-only: the driver's error, `SQLITE_READONLY` (3.1) |
| The platform's own | | Errors that are not about the format: a busy or full database, I/O and file-system errors (2.13), a cancelled context in Go |

`verify` reports a **status**, not an error: `valid`, `changed` or `invalid`
(2.10).

### 3.3 Which error wins

When several errors apply, the first check wins, and the order is part of the
specification. It follows one rule:

1. An operation that creates something checks the **new ID** first
   (`ID_TAKEN`, `HARD_DELETED`). `copy` is the exception: how many IDs it
   needs depends on what it copies, so it looks up the node and the target
   folder first. `create_file_with_content` is the other: it is
   `create_file`, then `write` on the new file, and does all checks of the
   one, then all of the other.
2. Then it looks up the **node** it works on and checks its kind (`NOT_FOUND`,
   `IS_ROOT`, `NOT_A_FILE`). An argument that refers to the node, such as a
   version of the file, counts as part of the lookup.
3. Then the **arguments** (`INVALID_NAME`, `INVALID_MEDIA_TYPE`,
   `INVALID_TEXT`).
4. Then the **state** of the tree (trash, flags, the key, names).
5. Last, the **limits** that only a large tree or a long history reaches
   (`NESTED_TOO_DEEP`, `VERSION_TOO_LONG`).

`soft_delete` and `restore` are about the node's own trash state, so they
check it right after the lookup; so do `soft_delete_version` and
`restore_version` for the version's. The exact order of every operation is in
`spec/Amqhora/Tree.lean` and `Content.lean`, and the conformance tests check
it (`spec/Amqhora/Trash.lean`, `Previews.lean`, `Signatures.lean`,
`Encryption.lean`, `Copy.lean` and `Metadata.lean` for the other slices). The key check (`NOT_ENCRYPTED`, then
`LOCKED`) comes right before `NAME_TAKEN` in the tree operations and right
before `VERSION_TOO_LONG` in `write` and `revert`. In a streamed write the
key check includes, last, that the data key is the one the content was read
with (2.4).

`move_as` is `move` with `rename`'s name checks. The name is an argument, so
`INVALID_NAME` comes right after the lookups of the node and the target, where
`copy` checks a new name; `CYCLE` is about where the target is, so it stays
with the state checks, as in `move`. `NAME_TAKEN` is about the new name in
the target. Two checks follow `rename` rather than `move`, so that a
`move_as` that stays in its folder is exactly `rename`:

- `IN_TRASH` applies only to a new folder. `rename` allows a node below a
  soft-deleted folder, so a `move_as` that stays there does too.
- A sealed node always needs the key (`LOCKED`), as for `rename`. Its new name
  is sealed again, and telling whether it differs from the old one needs the
  plain text. So a `move_as` that keeps a sealed name needs the key where
  `move` may not; with a plain name it is exactly `move`.

As for `rename` and `move`, a soft-deleted node can take a name that is in
use, and the flags do not matter: a read-only, non-deletable node moves. The
generator checks every `move_as` that stays in its folder or keeps its plain
name against `rename` or `move`.

Every operation of the model is an ordered list of named checks, each with
its error code, and fails with the code of the first check that fails. A
check's name says what it is about: an argument (`id`, `parent`, `name`,
`version_id`, `new_version_id`) or the state (`container`, `depth`,
`version`). The names are stable; `write.` marks the checks of
`create_file_with_content` that are those of `write`. The table is generated
from the model by `make conformance`. For every two neighbouring checks with
different codes that one state can fail together, the conformance tests hold a
step that fails both and expects the first code, so they fix the whole order;
the generator lists the pairs no state reaches, with the reason.

<!-- BEGIN check order: generated by `make conformance` from spec/Amqhora -->

| Operation | Checks, in order |
|---|---|
| `create_folder`, `create_file` | `ID_TAKEN` (id.unused), `HARD_DELETED` (id.not_hard_deleted), `INVALID_NAME` (name.valid), `NOT_FOUND` (parent.exists), `NOT_A_FOLDER` (parent.folder), `IN_TRASH` (parent.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free), `NESTED_TOO_DEEP` (depth.limit) |
| `rename` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `INVALID_NAME` (name.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free) |
| `move` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_FOUND` (parent.exists), `NOT_A_FOLDER` (parent.folder), `CYCLE` (parent.not_inside_id), `IN_TRASH` (parent.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free), `NESTED_TOO_DEEP` (depth.limit) |
| `soft_delete` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `IN_TRASH` (id.not_soft_deleted), `NOT_DELETABLE` (id.deletable) |
| `restore` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_IN_TRASH` (id.soft_deleted), `INVALID_NAME` (name.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free) |
| `set_deletable` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root) |
| `purge` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_DELETABLE` (id.deletable) |
| `set_writable` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_A_FILE` (id.file) |
| `move_as` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_FOUND` (parent.exists), `NOT_A_FOLDER` (parent.folder), `INVALID_NAME` (name.valid), `CYCLE` (parent.not_inside_id), `IN_TRASH` (parent.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free), `NESTED_TOO_DEEP` (depth.limit) |
| `set_property` | `INVALID_PROPERTY` (key.valid), `INVALID_PROPERTY` (value.valid) |
| `remove_property`, `empty_trash`, `lock`, `gc_blobs`, `remove_extension` | none: never fails |
| `set_keep_copies` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_A_FILE` (id.file), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable) |
| `write` | `ID_TAKEN` (new_version_id.unused), `HARD_DELETED` (new_version_id.not_hard_deleted), `INVALID_MEDIA_TYPE` (media_type.valid), `INVALID_TEXT` (text.valid), `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `VERSION_TOO_LONG` (version.length) |
| `set_head` | `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable), `IN_TRASH` (version_id.not_in_trash) |
| `revert` | `ID_TAKEN` (new_version_id.unused), `HARD_DELETED` (new_version_id.not_hard_deleted), `INVALID_TEXT` (text.valid), `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `VERSION_TOO_LONG` (version.length), `NOT_FOUND` (version_id.content) |
| `create_file_with_content` | `ID_TAKEN` (id.unused), `HARD_DELETED` (id.not_hard_deleted), `INVALID_NAME` (name.valid), `NOT_FOUND` (parent.exists), `NOT_A_FOLDER` (parent.folder), `IN_TRASH` (parent.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free), `NESTED_TOO_DEEP` (depth.limit), `ID_TAKEN` (write.new_version_id.unused), `HARD_DELETED` (write.new_version_id.not_hard_deleted), `INVALID_MEDIA_TYPE` (write.media_type.valid), `INVALID_TEXT` (write.text.valid), `NOT_FOUND` (write.id.exists), `NOT_A_FILE` (write.id.file), `IN_TRASH` (write.id.not_in_trash), `NOT_WRITABLE` (write.id.writable), `NOT_ENCRYPTED` (write.container.encrypted), `LOCKED` (write.container.unlocked), `VERSION_TOO_LONG` (write.version.length) |
| `read_range` | `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `NOT_FOUND` (version_id.content), `LOCKED` (container.unlocked) |
| `soft_delete_version` | `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `IN_TRASH` (version_id.not_in_trash), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable), `IS_HEAD` (version_id.not_head) |
| `add_password`, `add_key` | `ID_TAKEN` (id.unused), `HARD_DELETED` (id.not_hard_deleted), `INVALID_KEY` (secret.valid), `INVALID_TEXT` (label.valid), `LOCKED` (container.unlocked) |
| `unlock` | `NOT_ENCRYPTED` (container.encrypted), `WRONG_KEY` (secret.matches) |
| `seal` | `NOT_FOUND` (id.exists), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `SIGNED` (versions.not_signed) |
| `restore_version` | `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `NOT_IN_TRASH` (version_id.soft_deleted), `IN_TRASH` (id.not_in_trash), `NOT_WRITABLE` (id.writable) |
| `set_preview` | `NOT_FOUND` (id.exists), `INVALID_PREVIEW` (max_px.valid), `INVALID_PREVIEW` (image.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked) |
| `use_as_container_preview` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked) |
| `remove_previews`, `remove_node_property` | `NOT_FOUND` (id.exists) |
| `sign_version` | `ID_TAKEN` (new_signature_id.unused), `HARD_DELETED` (new_signature_id.not_hard_deleted), `INVALID_TEXT` (signer.valid), `NOT_FOUND` (id.exists), `NOT_A_FILE` (id.file), `NOT_FOUND` (version_id.exists), `NOT_FOUND` (version_id.of_file), `IN_TRASH` (version_id.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked) |
| `verify` | `NOT_FOUND` (id.exists), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `UNSUPPORTED_VERSION` (id.scheme_supported) |
| `sign_container` | `ID_TAKEN` (new_signature_id.unused), `HARD_DELETED` (new_signature_id.not_hard_deleted), `INVALID_TEXT` (signer.valid) |
| `remove_key` | `NOT_FOUND` (id.exists), `LOCKED` (container.unlocked), `LAST_KEY` (id.not_last) |
| `rekey` | `ID_TAKEN` (id.unused), `HARD_DELETED` (id.not_hard_deleted), `INVALID_KEY` (secret.valid), `INVALID_TEXT` (label.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `SIGNED` (versions.not_signed) |
| `copy` | `NOT_FOUND` (id.exists), `IS_ROOT` (id.not_root), `NOT_FOUND` (parent.exists), `NOT_A_FOLDER` (parent.folder), `ID_TAKEN` (new_ids.unused), `HARD_DELETED` (new_ids.not_hard_deleted), `INVALID_NAME` (name.valid), `IN_TRASH` (id.not_in_trash), `IN_TRASH` (parent.not_in_trash), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `NAME_TAKEN` (name.free), `NESTED_TOO_DEEP` (depth.limit) |
| `set_node_property` | `NOT_FOUND` (id.exists), `INVALID_PROPERTY` (key.valid), `INVALID_PROPERTY` (value.valid) |
| `register_extension` | `INVALID_TABLE` (name.valid), `INVALID_PROPERTY` (purpose.valid), `INVALID_PROPERTY` (owner.valid) |
| `search` | `INVALID_QUERY` (query.valid), `INVALID_QUERY` (limit.valid) |
| `seal_value` | `INVALID_TABLE` (table.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked) |
| `open_value` | `INVALID_TABLE` (table.valid), `NOT_ENCRYPTED` (container.encrypted), `LOCKED` (container.unlocked), `CORRUPT` (value.opens) |
| `merge` | `OTHER_CONTAINER` (from.same_container), `CORRUPT` (roots.intact), `WRONG_KEY` (from.same_data_key), `LOCKED` (container.unlocked) |

<!-- END check order -->

`import` checks the archive's directory (damaged), `NOT_FOUND` (target),
`NOT_A_FOLDER`, the archive as a whole (damaged), then per entry the checks of
`create_folder` or `create_file`, its content (damaged) and the checks of
`write`. With `update_existing`, a file entry whose name a file holds runs
the checks of `create_file` only up to the name check, then its content
and the checks of `write` on that file; details in 2.13.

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
    int keep_copies "per branch, NULL = all"
    int deleted_at "soft delete"
  }
  versions {
    blob id PK "UUIDv7"
    blob node_id FK
    blob parent_id FK "NULL = first version"
    text version "1, 2, 2.1.1"
    blob blob_hash FK
    text media_type
    int deleted_at "version trash"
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
  node_properties {
    blob node_id PK, FK
    text key PK "1 to 255 bytes"
    any value "TEXT, at most 64 KiB"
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
  nodes and versions (`kind`); a version's tombstone keeps its file and
  version string (2.5), again without a foreign key. Triggers keep the link instead: deleting a node
  or version adds its tombstone (`nodes_tombstone`, `versions_tombstone`), and
  inserting a row with a tombstoned ID is refused (`nodes_parent_insert`,
  `versions_insert_check`).
- **`encryption_keys`** (2.11) is referenced from inside sealed values: each
  sealed value starts with the `key_id` of its data key, so the link is in the
  bytes of a value, not in a column.
- **`extension_tables`** (2.14) names tables, not rows: a foreign key cannot
  point at a table.

| Table or view | Holds |
|---|---|
| `meta` | Format-owned container metadata (2.8) |
| `container_properties` | The app's own container metadata (2.8) |
| `nodes` | The tree (2.1), names (2.2), flags (2.6), the head of each file |
| `versions` | The version tree of every file (2.3); immutable except `deleted_at` and, when pruning, `parent_id` |
| `blobs`, `blob_chunks` | Content, once per hash, in chunks (2.4) |
| `tombstones` | IDs of purged nodes and versions, with the file and string of each version (2.5) |
| `node_properties` | Key-value metadata per node: recommended keys such as `title` and `purpose`, and the app's own (2.8) |
| `extension_tables` | The register: what each app-defined table is for (2.14) |
| `previews` | Images of nodes; the root's stand for the container (2.9) |
| `signatures` | Signatures of versions and of the container, with the signed payload (2.10) |
| `encryption_keys` | Wrapped keys of sealed containers (2.11) |
| View `live_nodes` | Everything not in the trash, with its path, depth and current version |
| View `trash` | Nodes soft-deleted themselves (not their contents) |
| View `version_tips` | Versions not in the trash without such a descendant: the branch tips |

Design choices worth knowing:

- **All tables are `STRICT`**, so SQLite enforces column types. `json_valid`
  in a CHECK needs **SQLite 3.38 or later**.
- `nodes.name`, `versions.comment` and `versions.created_by` have type `ANY` on
  purpose: a `TEXT` value is plain, a `BLOB` value is sealed (2.11).
- **Triggers** enforce the tree rules as a second line of defence: valid
  parents, no cycles, nothing new in the trash, frozen read-only files,
  protected nodes, immutable versions, tombstones on delete. The libraries
  check first, so that callers get an error code rather than a trigger
  message.
- `role` says what a file means to the app (`main-document`, `avatar`, …).
  Roles starting with `amqhora:` are reserved.
- **Canonical and derived data:** every table above is canonical. Derived data
  (search indexes, thumbnails, caches) belongs in tables prefixed `cache_`,
  which a reader MAY drop and rebuild at any time. The full-text index
  `cache_search` (2.14) is one.

The complete schema is in [appendix A](#appendix-a-the-schema).

## 5. Rules for readers and writers

Rules have stable numbers (R1–R13, 1.1) that code and other documents refer
to; each says whom it binds (1.2).

### 5.1 Identification

- **R1.** A container MUST have `PRAGMA application_id = 0x414D5131` (`AMQ1`,
  at byte offset 68 of the file) and `PRAGMA user_version` set to the schema
  version.
- **R2.** A container's file extension is `.amqhora` and its media type
  `application/vnd.amqhora+sqlite3`, provisional until it is registered
  (section 11). An app whose documents are containers SHOULD give them its
  own extension, or a double one such as `ACME Report.amqhora.example`, and
  SHOULD set `meta.document_type` to its own media type.

### 5.2 Every connection

- **R3.** Writers MUST run `PRAGMA foreign_keys = ON` on every connection. The
  setting is not stored in the file; without it, cascades silently do nothing.
- **R4.** Readers and writers SHOULD run `PRAGMA trusted_schema = OFF`.

### 5.3 Files at rest

- **R5.** `PRAGMA auto_vacuum = INCREMENTAL` MUST be set when the file is
  created, before anything else is written, so the file can shrink later.
- **R6.** A closed container MUST be a single file (`journal_mode = DELETE`).
  A writer MAY use WAL while the file is open, but MUST checkpoint and switch
  back before closing, so no `-wal` or `-shm` file travels with it.
- **R7.** Writers SHOULD NOT edit a container in place on a network drive or
  in a cloud-sync folder (iCloud, Dropbox, OneDrive). They SHOULD work on a
  local copy and save atomically: `VACUUM INTO` a temporary file, then rename.

### 5.4 Untrusted files

A container from someone else can contain malicious triggers or views, which
would run inside the reading app. Readers MUST therefore:

- **R8.** Check `application_id` and `user_version` before anything else.
  Read `meta` (`format`, the versions and the other values) only after the
  schema (R9) and `PRAGMA quick_check` (R10) have passed, in the order of the
  flowchart below: reading a table of a file whose schema is not yet known
  to be the canonical one could run what the file put there.
- **R9.** Compare the schema (`sqlite_schema`) with the canonical DDL of that
  version and refuse unknown triggers and views. Extension tables `x_…` and
  derived tables `cache_…`, with their indexes, are allowed (R12), and so are
  the shadow tables of such an FTS5 table, which carry its name as a prefix
  (`cache_search_data`, …). A schema that lacks a canonical table,
  `extension_tables` included, is refused. Three indexes only make queries faster: `nodes_parent`,
  `nodes_head` and `tombstones_version`. A schema that differs from the canonical one only in that some of
  exactly these three are missing is accepted. Any other difference is refused. `check`
  reports a missing one (`missing_index`), and `repair` creates it.
  The comparison ignores `--` comments and runs of white space in the
  stored statements, so that a file written with other line endings or
  alignment still opens. SQLite's own tables `sqlite_sequence` (for
  `AUTOINCREMENT` in an app's table) and `sqlite_stat1` and `sqlite_stat4`
  (from `ANALYZE`) are allowed. An entry whose `type`, `name` or
  `tbl_name` is not text, or whose `sql` is neither text nor NULL, makes
  `open` fail with `NOT_A_CONTAINER`, also an extension table's entry.
  SQLite reads a BLOB or a number there as text, but a library that reads
  the schema gets a value of another type, which drivers turn into text in
  different ways; refusing such entries makes all readers agree.
- **R10.** Open defensively and check what the file holds:
  - **R10.1** Open with `SQLITE_DBCONFIG_DEFENSIVE` and `trusted_schema =
    OFF`, and with `sqlite3_limit()` set to at most 256 MiB for
    `SQLITE_LIMIT_LENGTH` (the longest string or BLOB; a chunk has at most
    64 MiB, R13) and at most 1 MiB for `SQLITE_LIMIT_SQL_LENGTH`. An
    implementation whose SQLite driver cannot set one of these MUST say so
    in its documentation; 8.6 lists what each sets instead.
  - **R10.2** Run `PRAGMA quick_check`. It also checks CHECK constraints,
    but SQLite skips them on a connection opened read-only, so a read-only
    `open` lets a file with a broken CHECK constraint through. Every read
    therefore checks the values of each row it decodes against the
    schema's domains (types, flags, lengths, the lists of allowed values)
    and reports one outside them as `CORRUPT`, also in the rows `merge`
    loads from the other copy.
  - **R10.3** Check a file with a virtual table (`cache_search`, or an
    app's `x_` table) table by table instead (`sqlite_schema`, then every
    ordinary table, shadow tables included), skipping every virtual table,
    because `quick_check` would also run the virtual table's own check,
    which parses data the file controls. That way skips only SQLite's check
    of unused pages. A damaged search index is not an error: search
    rebuilds it (2.14). The same rule applies to `check`
    (`integrity_check`).
  - **R10.4** Before deriving a key from a password, check its
    `kdf_params`: 8 KiB to 1 GiB of memory, 1 to 16 passes, one lane and a
    16-byte salt; anything else is `CORRUPT`, so a file cannot make a reader
    spend unbounded memory or time.
  - **R10.5** Treat text in the file that is not valid UTF-8 as damage: in
    the schema (as is an entry that is not text at all, R9) or in `meta` it
    makes `open` fail with `NOT_A_CONTAINER`; anywhere else the operation
    that reads it fails with `CORRUPT`, and so does the dump of the
    conformance tests, except in node properties and the register of
    extension tables, where it shows such text with U+FFFD; search leaves
    such a node property out of the index. The exceptions are values the
    format does not interpret, such as `role`, which is copied byte for
    byte, as a merge or copy also copies node property values. A leading
    U+FEFF is kept. `check` reports each value that is not UTF-8
    (`invalid_text`), one finding per value, so that such a file does not
    look healthy while operations fail on it: the text of
    `container_properties` (key and value), `nodes` (`name` unless sealed,
    `role`), `versions` (`media_type`, and `comment` and `created_by`
    unless sealed), `node_properties` (key and value), `extension_tables`
    (`purpose`, `owner`), `encryption_keys` (`kdf_params`, `label`),
    `signatures` (`signer`) and `tombstones` (`version`). The other text
    columns of the core tables have CHECK constraints that only ASCII values
    meet, so `quick_check` already refuses such bytes there (`CORRUPT`,
    unless the file is opened read-only); `meta` and the schema fail
    `open`; the app's own tables are the app's. `repair` leaves such text
    alone: only the person or app that wrote it knows what it should say.
  - **R10.6** Never recurse to a depth that the file controls: walks up the
    tree or along version parents are bounded (by 255 levels and by the
    number of versions of the file).

The checks of `open`, in order (an illustration of R8–R10):

```mermaid
flowchart TD
  start([open]) --> a{"application_id = AMQ1?<br/>a SQLite file at all (not a directory)?"}
  a -- no --> nac[NOT_A_CONTAINER]
  a -- yes --> b{"user_version"}
  b -- "newer than the library" --> unsup[UNSUPPORTED_VERSION]
  b -- "unknown" --> nac
  b -- "1" --> c{"schema equals the canonical DDL?<br/>extras only x_… and cache_… tables<br/>and their indexes;<br/>nodes_parent, nodes_head,<br/>tombstones_version may be missing"}
  c -- no --> nac
  c -- yes --> d{"PRAGMA quick_check<br/>(also CHECK constraints,<br/>unless opened read-only)"}
  d -- fails --> cor[CORRUPT]
  d -- ok --> e{"meta valid?"}
  e -- no --> nac
  e -- yes --> f{"min_reader_version<br/>newer than the library?"}
  f -- yes --> unsup
  f -- no --> ok([open container])
```

### 5.5 Privacy

- **R11.** Old versions, soft-deleted nodes and free pages (deleted data stays
  on disk until overwritten) all travel with a shared file. Writers SHOULD set
  `PRAGMA secure_delete = ON`, and apps SHOULD offer "export a clean copy"
  (purge, then `VACUUM INTO`) whenever a container is shared. Derived tables
  (`cache_…`) can still hold text of deleted nodes, such as the search index
  before its next refresh, so a clean copy leaves every one of them out.

### 5.6 Extensions

- **R12.** Apps are welcome to keep their own data in the container, in
  ordinary SQLite tables with indexes, foreign keys to `nodes(id)` and so on.
  They MUST name them `x_<name>`, and `x_<vendor>_<name>` is recommended: the
  prefix guarantees that a future core table never clashes with an app's.
  Derived data, which any reader MAY drop at any time, goes in tables named
  `cache_<name>`. Apps SHOULD register each table in `extension_tables` with
  a purpose (2.14), so that people, tools and LLMs can tell what it is for.
  Extensions MUST NOT add triggers or views and MUST NOT change the core
  tables; for metadata of single files and folders, `node_properties` (2.8)
  needs no table at all. A foreign key from an extension table to a core
  table MUST refer to that table's primary key and use `ON DELETE CASCADE`,
  so that rows that belong to a node, a version or a blob go with it, and no
  app table can block a core operation or a merge. (A foreign key to columns
  that are not unique, such as `nodes(parent_id)`, is worse: SQLite then
  refuses every delete from the core table with "foreign key mismatch".)
  `check` reports both (2.14). Tips for a schema an LLM
  can read:
  - SQLite keeps each `CREATE` statement, comments included, in
    `sqlite_schema`, so a comment on each column is what a reader sees;
  - one row per thing, one column per fact;
  - a foreign key to `nodes(id) ON DELETE CASCADE` when rows belong to a
    node, so that they go with it.

**Writing app tables through your own connection.** The libraries offer
SQL on the app's tables only inside a new version's transaction (below). An
app otherwise writes them through its own SQLite
connection (a driver, an ORM, `sqlite3`), also while a library has the same
file open, for example a server that keeps documents in the container and
its own data in `x_…` tables. Each library opens such a connection on an
open container's file, as the driver's own type, with the settings of R3,
R4 and a busy timeout of 5 s (`open_app_connection`; a container in memory
has no file). Only the schema's triggers and CHECK constraints guard the
core tables against such a connection (they hold the limits of R13, among
others), so the app keeps the rules itself:

- **R12** for its tables, foreign keys included. A table without the prefix,
  a trigger or a view makes the next `open` fail (R9). A foreign key that
  breaks R12 and a table missing from the register only `check` reports, so
  run it in a test after the app's migrations.
- **R3:** `foreign_keys = ON` on every connection, or the cascades of R12 do
  nothing.
- **R5:** never set `auto_vacuum` to anything but `INCREMENTAL`. Some
  drivers set `NONE` on every connection by default; that does nothing
  until the next `VACUUM`, which then makes the file unable to shrink.
- **R6:** WAL is fine while the file is open, and lets readers and the one
  writer work at the same time, but a file that travels (a backup, a copy, a
  closed container) is in `journal_mode = DELETE`. Switching back needs the
  file to itself. The libraries' `close` switches a file in WAL mode back
  when no other connection has it open, without waiting; so close the app's
  connections first. SQLite sees another connection only once it has read
  in WAL mode: one that has just run `PRAGMA journal_mode = WAL` holds no
  lock yet, so a `close` in between switches the file back under it. The
  libraries' app connection takes a WAL option that switches and reads at
  once (`open_app_connection` with `wal`); an app that switches by hand
  reads right after. For a backup of a file that stays open, `VACUUM INTO`
  a new file and check its journal mode, as the command line's
  `amqhora backup` does.
- **A separate process.** Two copies of SQLite in one process MUST NOT open
  the same file: for example a driver with its own bundled SQLite and a
  library with another, both loaded into one process. File locks belong to
  the process, so closing the file in one copy drops the locks of the
  other, which can corrupt the file (SQLite, "How To Corrupt An SQLite
  Database File", 2.2.1). Run the library in a process of its own, or reach
  the file through one copy of SQLite only: each library's README names the
  driver that shares its copy (`rusqlite`, `modernc.org/sqlite`,
  `sqlite-jdbc`, `package:sqlite3`, `exqlite` and so `ecto_sqlite3`,
  `node:sqlite`).
- **One writer at a time.** SQLite lets one transaction write at a time, so
  each side waits for the other's write transactions. The libraries wait up
  to 5 seconds; give the app's connection a busy timeout of its own. A
  library writes large content in one transaction at the end of a streamed
  write, and the app's writes wait for it.
- **Changes from both sides are seen.** A library notices what another
  connection changed: search brings its index up to date (2.14), and a
  connection that holds the data key forgets it when another one rekeys
  (2.11).

**Rows that belong to a new version.** A write or a file's creation with
content can take a callback of the app (the `transaction` option of `write`
and `create_file` in every library), which runs in the transaction that
makes the version, after it, so that the app's
rows and the version commit together or not at all. The callback's
statements bypass the library's checks, so each library holds them to one
line, the same in all seven:

- exactly one statement per call, refused before anything after the first
  statement is compiled (compiling a `PRAGMA` already applies it), and
  before any of it runs, if the text holds a NUL character anywhere (SQLite
  would stop reading at it), starts with an empty statement (`;INSERT …`,
  `  ; SELECT 1`), or holds anything but white space and comments after
  the first statement's `;` (a second `;` too). White space is what
  SQLite's tokenizer takes as such: space, tab, line feed, form feed and
  carriage return, not a vertical tab. Text with only white space and
  comments holds no statement and is refused too. White space before the
  first statement also follows the tokenizer, which reads a run of white
  space that starts with one of those characters and may go on with
  vertical tabs too: ` \vSELECT 1` runs, ` \vVACUUM` is refused like
  `VACUUM`, and `\vSELECT 1` is refused, as SQLite cannot read it;
- parameters by position only: `?` and `?NNN`. A named parameter (`:a`,
  `@a`, `$a`, `#a`, Tcl's forms such as `$a(x)` and `$a::b` included) is refused
  before anything after the first statement is compiled, and so is a value
  that the language passes by name (Go's `sql.Named`, rusqlite's named
  parameters). `?NNN` is parameter NNN also with leading zeros (`?01` is
  `?1`), as SQLite numbers it, and every library reads a double-quoted word
  that names no column as a string, as SQLite's default build does;
- exactly as many parameter values as the statement takes
  (`sqlite3_bind_parameter_count`; TypeScript, whose `node:sqlite` does not
  expose it, counts by SQLite's rule from the statement's tokens: the
  largest index of `?` and `?NNN`), too few or too many, and each one a
  value the binding takes: a value that cannot be bound (a kind the
  language's binding does not know, text it cannot pass to SQLite, a name
  it cannot find) is refused too;
- reads only of ordinary tables of the `main` database (no view, also
  not one that a statement reads without naming its columns, as
  `SELECT count(*) FROM v`; no temporary table, no attached database),
  and of these any except the
  search index: `cache_search` and every table whose name starts with
  `cache_search_`. The library's own connection does not change `PRAGMA
  data_version`, so a forged index would look like one the library wrote
  itself (2.14);
- writes only to `x_…` tables and to `cache_…` tables other than the
  search index. SQLite's own bookkeeping goes with them: an insert into
  such a table with an `AUTOINCREMENT` column updates `sqlite_sequence`; a
  statement that writes `sqlite_sequence` itself is refused;
- no virtual table at all, read or write (an app's own FTS5 table and the
  pragma functions such as `pragma_table_info` included), no recursive
  common table expression (with or without the keyword `RECURSIVE`), no
  `PRAGMA`, `ATTACH`, `DETACH`, schema change, transaction or savepoint;
- no `EXPLAIN` (`EXPLAIN QUERY PLAN` included) and no `VACUUM`. The
  libraries refuse both by their first word, before SQLite compiles them:
  `EXPLAIN` shows a program instead of running it, and `VACUUM` cannot run
  in a transaction.

Each of these holds for the statements of triggers too. A refused
statement is the language's invalid-argument error. Every call of the
callback's transaction that fails fails the whole write, even if the
callback catches the error or carries on: a statement refused, a statement
SQLite cannot compile (a missing table, a syntax error; the invalid-argument
error too, in every library, as the libraries compile it before it runs), a
statement that fails in SQLite (a broken constraint, `RAISE(ABORT)` in a
trigger, a full disk), and the transaction's `set_keep_copies`, a failed
check of its own included. The write rolls back and fails with the error of the first
call that failed, and every further call is refused without running. SQLite itself
undoes only the failed statement, so a callback that carried on would
otherwise commit the new version with only part of its rows, which the
callback exists to prevent. A statement whose failure the app expects is
written so that it does not fail (`INSERT … ON CONFLICT DO NOTHING` or `DO
UPDATE`). The callback MUST NOT call its container. A call that the
library can tell is from the callback (Go and Rust only on the callback's
own goroutine or thread, where it would otherwise wait forever; Elixir in
the container's process, which runs the callback) is the
language's invalid-argument error, and so is the whole write, even if the
callback catches the error. What the callback returns, the write returns
with the new version's or file's ID. Go, Rust and TypeScript enforce the
line by asking SQLite's authorizer while the statement is compiled. Kotlin
and Dart, whose SQLite bindings offer no authorizer, and Elixir, whose
exqlite authorizer refuses by kind of action but cannot name tables, check
the compiled program as `EXPLAIN` gives it, trigger programs included;
Elixir finds views by name among the statement's tokens, as Dart and Kotlin
do. The opcodes are SQLite internals, so on first use Kotlin and Dart
verify with a fixed set of probe statements, on a private database in
memory, that they read this SQLite's programs correctly; if they misread
one, they refuse every statement of a callback. Elixir always runs the
SQLite that its pinned exqlite bundles, whose programs its tests check.

### 5.7 Limits

- **R13.** The limits below are fixed by the format, not configurable, so
  that a container written by one app opens in every other. Where the table
  names an error code, an operation that would exceed the limit fails with
  it; the other hard limits are SQLite's.

| What | Hard limit | Designed for | Reason |
|---|---|---|---|
| Name | 255 UTF-8 bytes (`INVALID_NAME`) | | File systems |
| Folder depth | 255 levels below the root (`NESTED_TOO_DEEP`) | up to 32 | Bounded recursive queries; path length on export |
| Path on export | | up to 1,024 bytes | Windows without long paths allows 260 characters |
| Version string | 255 bytes (`VERSION_TOO_LONG`) | | Reached only by branches of branches of branches |
| `comment` | 64 KiB (`INVALID_TEXT`) | a few lines | A comment, not a document |
| `created_by`, signer, key label | 1 KiB (`INVALID_TEXT`) | a name and an address | |
| Password | 1 to 1,024 UTF-8 bytes (`INVALID_KEY`) | | Argon2id cost is per byte; a pass phrase, not a document |
| Argon2id cost in a file | 8 KiB to 1 GiB, 1 to 16 passes (`CORRUPT`, R10) | 64 MiB, 3 passes | A file must not exhaust a reader's memory |
| Argon2id cost a library is told to use | the same range, checked when the container is created or opened (the language's invalid-argument error) | | A library must not write a file that other readers refuse |
| `change_count` | none: it wraps from 2^63 − 1 to −2^63 (2.7) | | Never fails |
| `media_type` | 255 bytes (`INVALID_MEDIA_TYPE`) | | |
| App property, node property | key 255 UTF-8 bytes, value 64 KiB (`INVALID_PROPERTY`) | short values | Metadata, not content |
| Extension table name | 255 bytes, `x_` or `cache_` then `[a-z0-9_]` (`INVALID_TABLE`) | | |
| Extension table purpose, owner | 1 byte to 64 KiB, 1 KiB (`INVALID_PROPERTY`) | a paragraph, a name | |
| Search query, limit | 4,096 bytes, 1 to 1,000 hits (`INVALID_QUERY`) | a few words | Bounded work per query |
| Indexed content | 16 MiB per version; larger content is not indexed | | Index size and refresh time |
| Preview | 16 to 4,096 pixels, PNG, JPEG or WebP (`INVALID_PREVIEW`) | up to 100 KB each | Thumbnails, not content |
| One version of one file | none (chunks, 2.4) | up to 1 GB | Copying and hashing take time |
| Chunk | 64 MiB | 4 MiB | Memory per chunk while reading or writing |
| Nodes per container | none | up to 100,000 | About 0.8 KB of metadata per file with 3 versions |
| Container size | 281 TB (SQLite) | up to 10 GB | Copying, syncing and `VACUUM INTO` get slow beyond |

**Note:** below about 100 KB per file, SQLite reads content faster than the file system
does ([SQLite's measurement](https://sqlite.org/fasterthanfs.html)), so many
small files are the format's best case.

## 6. Merging copies of a container

Two copies with the same `meta.container_id` can be merged, for example after
a file went back and forth by email or was edited on two devices:
`merge(other_copy)` merges another copy into this one, in one transaction,
and returns the conflicts it fixed that changed this copy (below). The other
copy does not change.
Containers with different IDs are not merged (`OTHER_CONTAINER`); import their
files instead (2.13).

Merging works because IDs are globally unique and versions never change: the
result is essentially the union of both copies. **Merging is symmetric and
idempotent**: A with B equals B with A, and merging again changes nothing, so
every tie is broken by data, never by which copy came first. The generator
checks both for every merge case, also after merges between three copies. The
model is `spec/Amqhora/Merge.lean`.

```mermaid
flowchart LR
  A[("copy A")] --> m{{"merge, one transaction"}}
  B[("copy B")] --> m
  m --> s1["1 checks"] --> s2["2 tombstones: union"] --> s3["3 nodes: later changed_at wins"]
  s3 --> s4["4 fix the tree"] --> s5["5 versions: union"] --> s6["6 version strings"] --> s7["7 heads"]
  s7 --> s8["8 prune"] --> s9["9 content, previews,<br/>signatures, properties,<br/>register, keys"]
  s9 --> R[("merged copy<br/>+ conflict report")]
```

1. **Checks, in this order:** another container gives `OTHER_CONTAINER`. A
   copy whose root is damaged gives `CORRUPT`: in either copy, the node with
   the root's ID is missing, has a tombstone, is not of type `root`, or has a
   parent. Two different data keys give `WRONG_KEY`. Keys in either copy, but
   neither unlocked, give `LOCKED`. Afterwards the merged copy is unlocked if
   either copy was.
2. **Tombstones:** the union. **A hard delete is final**: nothing with a
   tombstone comes back, also if the other copy made it non-deletable later.
3. **Nodes:** the union. For a node in both copies, the row with the later
   `changed_at` wins name, parent, role, flags, `keep_copies` and
   `deleted_at`. On equal times the larger `change_count` wins, then the
   larger name (by code point), `deleted_at`, parent ID, `is_deletable`,
   `is_writable`, `keep_copies` and whether the name is sealed (`null` and
   `false` first), then the larger `role` (normative, but outside the
   model, which has no roles, so the conformance suite does not test it).
   `change_count` and `updated_at` are the larger of the two,
   `created_at` the smaller. A name sealed in either copy stays sealed.
4. **The tree:** every fix counts as a change of the node (`change_count`
   plus one; times stay) and is reported:
   - a node whose folder the other copy hard-deleted goes to the root
     (`orphaned`);
   - a cycle from concurrent moves: the node of the cycle changed last
     (equal: larger ID) goes to the root (`cycle`);
   - a node more than 255 levels deep: of it and the folders above it that
     are not in the root, the one changed last goes to the root
     (`too_deep`);
   - two live nodes with the same name in one folder: the one changed later
     (equal: larger ID) gets the first free suffix, `notes (2).md`,
     `.profile (2)` (`renamed`). A name that would grow beyond 255 bytes
     loses characters at the end of the part before the extension, or, if
     that is not enough, at the end of the whole name.
5. **Versions:** the union, without the versions of hard-deleted files
   (they get tombstones). For a version in both copies: it is in the trash if
   either copy deleted it; its parent is the closer one that still exists,
   following parents through versions the other copy pruned; its version
   string is the longer, then the larger; sealed content wins over plain
   content unless only the plain content is signed.
6. **Version strings:** parents first, then by `created_at` and ID: a version
   whose string an earlier version of its file or a hard-deleted one uses, or
   that no longer descends from its parent's (2.3), gets a new one by the
   branch rule (`renumbered`). Signatures therefore do not cover version strings.
   If the branch rule would give a string longer than 255 bytes, the version
   takes the smallest unused string that has its parent's numbers with a
   larger last one, like a child that increases the last number (`…1.100`
   becomes `…1.102` when `…1.101` is taken). If even that is too long, it
   takes the same kind of string at its parent's parent, then further up.
   The first ancestor where one fits becomes its parent. If none fits, the
   version loses its parent and takes the smallest unused number. Such a
   version is reported as `too_long` instead of `renumbered`. Numbers can
   have up to 255 digits, so implementations work on digit strings, not on
   machine integers. A merge therefore never fails with `VERSION_TOO_LONG`.
7. **Heads:** the head of the copy whose file row has the later `updated_at`
   (then the later version, then the larger ID). A head that is gone or in
   the trash gives way to the other copy's head, then to the latest version
   not in the trash; if every version is in the trash, the head is restored
   from it (`restored`). Heads that do not descend from one another are a
   `branch`: the other head stays a branch tip, so nothing is lost.
8. **Pruning** runs again for every writable file, with its `keep_copies`.
9. **Content, previews, signatures, properties, the register and keys:** the union. Of
   two previews of a node and size, the newer wins, then the sealed one, then
   the larger image; previews of sealed content are sealed. A signature whose
   version is gone goes with it; one whose payload no longer matches is
   removed (`unsigned`). Of two rows of one signature (possible only in a
   damaged copy), the one whose payload matches wins, else the larger by
   payload, signature, public key, signer and time. Of two rows of one key
   wrapping (`encryption_keys`), the one with the larger label wins (no
   label first). Of two values of an app property, of the container
   or of a node (`node_properties`), the larger wins, in
   SQLite's order (`NULL`, numbers, text, `BLOB`; an integer before an equal
   real; the model has text only); a node's properties go
   with the node. Of two entries of the register of extension tables
   (`extension_tables`), the later `changed_at` wins, then the larger
   purpose, then the larger owner (none first). The rows of the app's own
   tables (`x_…`, `cache_…`) are not merged, since only the app knows what
   they mean: the merged copy keeps this copy's rows, and rows that refer to
   nodes, versions or blobs the merge removes go by their foreign keys
   (R12). Removing a property or an
   entry is not merged: there is no tombstone for it, so it comes back from a
   copy that still has it. A signature payload that is not UTF-8 matches nothing.
   Only content that a version of the merged copy uses stays: plain content
   that one copy sealed goes, as `seal` removes it, and so does any other
   content no version uses, as `gc_blobs` would remove it. Passwords and keys
   are the union too: **a password removed in one copy comes back** from a
   copy made before. After `rekey` to a new data key, change the password on
   other devices or replace their copies: older copies no longer merge
   (`WRONG_KEY`). The same holds for two copies that each added a first
   password on their own.

| Conflict | Fix, reported to the app |
|---|---|
| Both copies changed the same file | One head wins, the other stays a branch tip (`branch`) |
| Two live nodes with the same name in one folder | The later one gets a suffix (`renamed`) |
| Concurrent moves create a cycle | The node of the cycle changed last goes to the root (`cycle`) |
| Concurrent moves nest deeper than 255 levels | The node on the path changed last goes to the root (`too_deep`) |
| A new file in a folder the other copy hard-deleted | It goes to the root (`orphaned`) |
| A new file in a folder the other copy soft-deleted | It stays in the trash with its folder |
| Hard-deleted in one copy, made non-deletable in the other | The hard delete wins |
| Two versions with the same string | The later one is renumbered (`renumbered`) |
| The new string would be longer than 255 bytes | The next free number at the parent's level, or an ancestor's, which becomes the parent (`too_long`) |
| Both heads in the trash | The latest version not in the trash becomes the head; if there is none, the winning head is restored (`restored`) |
| A signature that no longer matches its version | It is removed (`unsigned`) |

**The report holds only what this merge changed in this copy**, so a merge
that changes nothing reports nothing, and merging the same copies again
reports nothing. The merged copy does not depend on the direction; the report
does. A fix is reported if:

| Conflict | Reported if, in the copy merged into, |
|---|---|
| `renamed` | the node is new, or had another name |
| `cycle`, `too_deep`, `orphaned` | the node is new, or had another parent |
| `renumbered`, `too_long` | the version is new, or had another string or parent |
| `restored` | the version is new, or was in the trash |
| `branch` | its head is no longer the head, or the other copy's head is a new version: the merge added the second tip or made this copy's head one |
| `unsigned` | it had the signature |

Winners are chosen by device clocks, so a device with a wrong clock can win
where it should not; hybrid logical clocks would fix this without a format
change. With `keep_copies = 0`, the common ancestor of two edits is usually
gone, so both versions are kept and comparing their content is up to the app.

## 7. Open decisions

This section is informative.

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

Subsections 8.3 and 8.4 are normative; the others are informative.

Amqhora is meant to have several independent implementations that behave
identically. Projects that achieved this (WebAssembly, JSON Schema, Protocol
Buffers) share one lesson: a precise specification catches design bugs, and a
shared test suite keeps implementations from drifting apart.

### 8.1 The parts of the specification

| Part | Defines | Location |
|---|---|---|
| SQL schema | What a valid file contains | `schema/amqhora-1.sql` |
| Lean 4 model | What every operation does, including the error and its check order | `spec/` |
| This document | Concepts, reasons, rules, byte layouts | `SPECIFICATION.md` |
| Conformance suite | The expected result of every generated step; every implementation MUST pass it | `conformance/` |

Section 1 says which part decides while two of them disagree.

```mermaid
flowchart LR
  schema["schema/amqhora-1.sql"] -- "make schema-sync" --> copies["SPECIFICATION.md appendix<br/>impl/dart/lib/src/schema.dart<br/>impl/go/schema.sql<br/>impl/rust/schema.sql<br/>impl/kotlin/…/schema.sql<br/>impl/elixir/lib/amqhora/schema.sql<br/>impl/typescript/src/schema.ts"]
  lean["spec/Amqhora/*.lean<br/>model + invariants"] --> proofs["Proofs.lean<br/>(lake build)"]
  lean --> gen["spec/Vectors.lean, ExchangeVectors.lean<br/>check wellFormed after every step"]
  gen -- "make conformance" --> json["conformance/*.json"]
  json --> dart["Dart runner"]
  json --> go["Go runner"]
  json --> rust["Rust runner"]
  json --> kotlin["Kotlin runner"]
  json --> elixir["Elixir runner"]
  json --> typescript["TypeScript runner"]
  copies --> dart
  copies --> go
  copies --> rust
  copies --> kotlin
  copies --> elixir
  copies --> typescript
```

### 8.2 What the Lean model covers

- **Model:** nodes, versions, blobs, tombstones and properties as abstract
  state; every operation as a function returning a new state or an error code.
  IDs are natural numbers and times are passed in, so results never depend on
  a clock.
- **Proofs:** for every operation and every reachable container, node IDs stay
  unique, tombstones only grow, purged IDs never return, non-deletable nodes
  survive, versions are never lost without a tombstone, and read-only files
  keep their content. The tree (single root, valid parents, no cycles, unique
  and valid names, depth), version strings, heads, blobs and chunks,
  previews, signatures, keys and app properties stay valid in every
  container that operations can reach. The reads find what the state holds
  (a node at its own path, children and versions each once, in order), two
  payloads with the same canonical text are the same value, and merge's
  checks and its joining of rows do not depend on the order of the copies.
- **Checks:** what is not proven (unique blob hashes, a signature matching
  its version after `rekey`, a version sealed exactly when its blob is, node
  properties of existing nodes) is part of a computable `State.wellFormed`,
  which the generator runs after every generated step. `spec/README.md`
  lists each invariant with its theorem or why it is only checked.
- **Test generation:** hand-written scenarios plus pseudo-random operation
  sequences, each step with its expected result, and the final state.

Not covered by proofs: cryptographic primitives (checked against official test
vectors) and byte layouts (defined here).

### 8.3 Requirements for every implementation

This subsection is normative.

- **I1. A validator** that says whether a file is valid, with the defined
  behaviour for invalid files: the checks of `open`, and `check` (3.1).
- **I2. The error codes** of 3.2, identical in every language, in the check
  order of 3.3.
- **I3. Replaceable clock, ID source and random source**, so tests can
  expect exact results. Which random bytes each operation draws and in which
  order (data keys, key IDs, salts, nonces; rows by ID, chunks by `seq`) is
  part of the contract, listed in `conformance/README.md` ("Random bytes"):
  the same sources give the same stored bytes in every language.
- **I4. A canonical dump** of the state as JSON (`conformance/README.md`).
- **I5. A bundled SQLite** of version 3.38 or later; system SQLite on mobile
  platforms can be older.
- **I6. No hidden sources of difference:** names are compared as bytes and
  never normalised; no operation reads a clock or random numbers except
  through I3 (the triggers do not either); compressed bytes are never
  compared, hashes always cover the uncompressed content; signature payloads
  contain only integers and strings.

### 8.4 Conformance suite

This subsection is normative, except its Status column: every implementation
MUST pass the suite.

| Part | Status |
|---|---|
| Operation sequences: steps, expected codes, final dump, content read-back, the reads on the final state | ✅ `tree.json`, `content.json`, `history.json`, `previews.json`, `signatures.json`, `encryption.json`, `copy.json`, `metadata.json`, `values.json` |
| Damaged and foreign files every implementation MUST accept or reject (R8–R10, R12): a container damaged with SQL or in its bytes, reopened; expected codes, `check` findings, steps after opening | ✅ `open.json` (expectations from the rules, not from the model) |
| Import of ZIP files and SQLite Archives (damaged ones too) and export to ZIP, SQLite Archive and a folder: expected codes, entries, round trips | ✅ `exchange.json` |
| Merge cases, with up to three copies and merges between them, checked in both directions and merged twice | ✅ `merge.json` |
| The statements of the write callback (5.6, "Rows that belong to a new version"): each one runs or is refused, a refused one also when the callback ignores the error, and the app's rows afterwards | ✅ `write_guard.json` (expectations from the rules, not from the model) |
| Crypto vectors: Ed25519 (RFC 8032) | ✅ `crypto.json` |
| Crypto vectors: HMAC-SHA-256 (RFC 4231), HKDF (RFC 5869), XChaCha20-Poly1305, Argon2id, Amqhora's derived keys, MACs and sealed values | ✅ `crypto.json` |
| The bytes stored, salts, nonces and ciphertexts included, with the same random source: compared across the implementations, as the model has no XChaCha20 or Argon2id (`make conformance-cross`) | ✅ raw dumps of the cases of `tree.json`, `content.json`, `history.json`, `previews.json`, `signatures.json`, `encryption.json`, `copy.json`, `exchange.json`, `metadata.json`, `values.json` and `merge.json` |

### 8.5 How the specification changes

```mermaid
flowchart LR
  p["Proposal<br/>(SPECIFICATION.md)"] --> l["Lean model<br/>+ proofs"] --> t["Generated tests"] --> i["Dart, Go, Rust, Kotlin,<br/>Elixir, TypeScript and Blood pass"] --> r["Release"]
```

The format is versioned (`meta.format_version`, `PRAGMA user_version`, 2.8);
`meta.min_reader_version` tells older readers whether they can open a file.
This document has a revision of its own, in the status line at the top;
appendix D lists the drafts.

### 8.6 Implementations and status

| Language | Notes |
|---|---|
| Dart | For Flutter on mobile and desktop and for the command line, not the web. Synchronous like `package:sqlite3`. Signatures and encryption use libsodium (Ed25519, XChaCha20-Poly1305, Argon2id) through `dart:ffi`, loaded on first use. SHA-256, HMAC and HKDF use the system's library where there is one (CommonCrypto, OpenSSL's `libcrypto`, CNG's `bcrypt`), else libsodium, else `package:crypto`, so plain content needs no libsodium. Imports inflate with the system's zlib, else with an inflater in Dart |
| Go | The second independent implementation, which shows where the specification is vague. Uses `modernc.org/sqlite` (pure Go, no C compiler), the standard library's `crypto/ed25519`, `crypto/hkdf` and `crypto/hmac`, and `golang.org/x/crypto` for XChaCha20-Poly1305 and Argon2id |
| Rust | Uses `rusqlite` with SQLite bundled (compiled into the crate), the RustCrypto crates for Ed25519, XChaCha20-Poly1305, Argon2id, HKDF and HMAC, and `flate2` for ZIP files. Synchronous |
| Kotlin | A library for the JVM (built with JDK 21, runs on Java 17, so Android can use it). Uses `org.xerial:sqlite-jdbc` through plain JDBC with the SQLite it bundles, Bouncy Castle for Argon2id, Ed25519 signing, ChaCha20-Poly1305, HMAC and HKDF, plus hand-written HChaCha20 (for XChaCha20-Poly1305) and Ed25519 verification. Synchronous. Sets the `sqlite3_limit()` values of R10 and, in place of `SQLITE_DBCONFIG_DEFENSIVE`, which sqlite-jdbc cannot set, `cell_size_check` and `mmap_size = 0` (below) |
| Elixir | For apps on the BEAM, Phoenix among them, and for Ecto on the container's file (`Amqhora.Ecto`, with `ecto_sqlite3` as an optional dependency). Uses `exqlite` with the SQLite it bundles (3.55), the driver under `ecto_sqlite3`, so that the library and Ecto share one copy of SQLite; Erlang's `:crypto` (OpenSSL) for HMAC, HKDF, ChaCha20-Poly1305 and Ed25519, HChaCha20 written in Elixir (for XChaCha20-Poly1305), and a NIF with the reference implementation of Argon2id, so building needs a C compiler. An open container is a process that owns its connection; calls are synchronous for the caller. Sets `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values of R10 through a SQLite extension of its own, and `cell_size_check` and `mmap_size = 0` (below) |
| TypeScript | For Node.js 26 or later: command-line tools, servers and Electron-style desktop apps, not the web. Uses Node's built-in `node:sqlite` and `node:crypto` (XChaCha20-Poly1305, Argon2id, HKDF, HMAC, Ed25519), so it has no runtime dependency and no native add-on. Synchronous like `node:sqlite`; `AsyncContainer` runs a container on a worker thread and offers the same operations as promises |
| Blood | 📐 Experimental, because Blood is a pre-alpha language (toolchain 0.0.25). Uses the SQLite 3.54.1 amalgamation, compiled in with a small C layer of its own (`csrc/amqhora_native.c`) that also holds the authorizer of the write callback and the busy handler, and Blood's standard library for SHA-256, HMAC, HKDF, XChaCha20-Poly1305, Argon2id and Ed25519, with an Ed25519 verifier of its own for the keys of mixed order that strict verification accepts (section 2.10). Synchronous. Sets `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values of R10 |

**What `open` sets for R10.1 in each library.** Rust, Go and Blood apply both
`SQLITE_DBCONFIG_DEFENSIVE` and `sqlite3_limit()`, and so does TypeScript,
through the options `defensive` and `limits` of `node:sqlite`. Elixir applies
both through a small SQLite extension of its own (`c_src/amqhora_sqlite.c`),
which each of its connections loads right after opening, because exqlite
offers neither `sqlite3_db_config` nor `sqlite3_limit`; like Kotlin, it also
sets `cell_size_check = ON` and `mmap_size = 0`. Dart applies
`SQLITE_DBCONFIG_DEFENSIVE`, and the limits only with a SQLite library that
exports `sqlite3_limit` (the system's; the one package:sqlite3 downloads does
not). Kotlin sets the limits but not `SQLITE_DBCONFIG_DEFENSIVE`, which
sqlite-jdbc cannot set (its native library exports no `sqlite3_*` function).
It sets what SQLite's security guide recommends for untrusted database files
instead: `trusted_schema = OFF`, `cell_size_check = ON`, `mmap_size = 0` and
`quick_check` first. Defensive mode only refuses statements (such as
`writable_schema = ON`) that the library never runs and that a file cannot
run, because R9 refuses unknown triggers and views. What is lost is a second
line of defence against a bug in the library's own SQL (`TODO.md`).

Work proceeds in vertical slices, each complete in Lean, tests and every
implementation before the next.

| Slice | Lean model | Proofs | Conformance tests | Dart | Go | Rust | Kotlin | Elixir | TypeScript | Blood |
|---|---|---|---|---|---|---|---|---|---|---|
| Folder tree and app properties | ✅ | Partly | 276 cases, 11,025 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Versions and content | ✅ | Partly | 232 cases, 9,114 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Version trash, pruning, emptying the trash | ✅ | Partly | 216 cases, 8,270 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Merging (section 6) | ✅ | Checked: symmetric, idempotent, invariants hold | 162 cases, 8,493 steps (6 of them on metadata) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Previews | ✅ | Partly | 105 cases, 4,068 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Field encryption, sealing what is stored, a new data key | ✅ | Partly | 119 cases, 4,580 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Sealed values in extension tables (2.11) | ✅ | Partly | 56 cases, 2,127 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Copies | ✅ | Partly | 107 cases, 4,595 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Signatures (Ed25519) | ✅ | Partly | 108 cases, 4,119 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Metadata: node properties, extension tables, search (2.8, 2.14) | ✅ | Partly | 115 cases, 4,270 steps | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Exchange: ZIP, SQLite Archive, folder (2.13) | Imports as model operations | | 242 cases, 783 steps (147 ZIP imports, 53 SQLite Archive imports, 11 folder imports, 31 exports) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Opening damaged and foreign files (R8–R10, R12) | Setup as model operations | | 104 cases, 357 steps (51 `NOT_A_CONTAINER`, 8 `CORRUPT`, 5 `UNSUPPORTED_VERSION`, 40 that open) | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| Cryptographic vectors (`crypto.json`) | | | 3 Ed25519, 27 Ed25519 verification, 2 HMAC, 1 HKDF, 1 XChaCha20-Poly1305, 2 Argon2id | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

The web is not supported: a browser cannot edit a user's file in place, the
Dart library relies on `dart:io` and native libraries, and the TypeScript
library on Node.js's `node:sqlite` and `node:fs`.

## 9. Security considerations

This section is informative. It gathers the threats the format is designed
against and points to the rules that meet them; the requirements are in the
sections it cites.

| Threat | What meets it | Where |
|---|---|---|
| A container from someone else, crafted to run code in the reader or to exhaust it: triggers, views, huge values, deep trees, costly key derivation, damaged pages | The schema compared exactly, a defensive connection with limits, `quick_check`, the checks of every row read, bounded walks | R8–R10, R13 |
| An archive or folder from someone else, imported: entries that overlap, sizes that lie, names that leave the folder | One accepted ZIP layout, sizes and CRC-32 checked while inflating, one chunk in memory, names checked as names of the format (no `/`, `.` or `..`) | 2.2, 2.13 |
| Someone who holds the file but not the key | Sealed names, content, comments, authors and previews | 2.11 |
| Someone who can change the file without the key | Sealed values bound to their place; signatures over versions and the container | 2.10, 2.11 |
| An app's own SQL on the container's file | Triggers and CHECK constraints in the schema; the rules for extension tables | R12, appendix A |

What the format does not protect:

- **What field encryption leaves readable**: structure, sizes, times, roles,
  node properties and the other items of the table in 2.11. Whole-file
  encryption (SQLCipher, 2.11) is the option when those matter.
- **Clear metadata, and the file as a whole.** Without a signature, someone
  who can write the file can change times, flags or `media_type`, point a
  version to another blob of the same container, delete rows, or put back an
  older copy of the whole file. A signature detects changes to what it
  covers (2.10); nothing in the format detects a return to an older, validly
  signed state.
- **Trust in a signer.** A signature names its public key; whose key it is,
  and whether to trust it, is settled outside the file (2.10).
- **A copy to merge.** A merge takes the other copy's tombstones as final and
  adds its nodes, versions, content, previews, signatures and properties
  (section 6), so a copy with the same `meta.container_id`, which is not
  secret, can delete any node but the root, also a non-deletable one. An app therefore
  merges only copies whose author it would also let edit the original.
- **Weak passwords.** Argon2id makes each guess expensive, not impossible.
  The cost is stored in the file and may be as low as 8 KiB and 1 pass
  (R10.4); the libraries use 64 MiB and 3 passes (2.11). How well a password
  protects a file depends on the cost its writer chose.
- **Revocation.** `remove_key` does not take the data key from someone who
  already has it; `rekey` does, for this copy only (2.11).
- **The random source.** Data keys, key IDs, salts and 24-byte nonces are
  drawn at random; with XChaCha20-Poly1305, random nonces are safe, provided
  the source is a cryptographically secure one. The replaceable random
  source of I3 exists for tests.
- **SQLite itself.** Every reader parses the file with SQLite; a bug there
  affects all of them. I5 asks for a bundled SQLite of 3.38 or later, so the
  SQLite a reader runs comes with the library and is updated with it.
- **Work proportional to the file.** The limits bound each value, each walk
  and each query (R13, 2.14), but `quick_check`, `check` and an import still
  take time in proportion to the size of the file or archive.

## 10. Privacy considerations

This section is informative.

- **What a shared container tells.** The names and content of its files, the
  author (`created_by`) and comment of each version, times to the
  millisecond, app properties and node properties, the app that made it
  (`meta.document_type`, and the owner and purpose of extension tables), and
  the names and public keys of signers. Field encryption hides names,
  content, comments, authors and previews, not the rest (2.11).
- **History travels with the file.** Old versions, the version trash, the
  trash, tombstones (with the file and version string of a deleted version),
  derived tables such as the search index, and free pages that still hold
  deleted data. R11 asks writers to set `secure_delete` and apps to offer a
  clean copy for sharing (`export_clean_copy`, 2.13), which leaves out the
  trash, tombstones and, unless the app asks for them, old versions, and
  gets a new container ID.
- **The container ID links copies.** `meta.container_id` is the same in every
  copy of a container, so it lets whoever sees two copies tell that they are
  one document, across people and devices. Only a clean copy gets a new one.
- **Previews show content.** A plain file's previews are plain thumbnails;
  sealing the content seals them (2.9, 2.11).
- **Files next to the container.** While a container is open, SQLite's
  journal or WAL file beside it holds pages of the container; R6 removes it
  when the container closes. A sync service can still upload it in between
  (R7).

## 11. IANA considerations

This section is informative: no registration has been requested yet, and the
name may still change (see the status line at the top). When the format is
frozen, the media type of R2 will be registered following RFC 6838:

| Field | Value |
|---|---|
| Type name | `application` |
| Subtype name | `vnd.amqhora+sqlite3`, with the suffix `+sqlite3` as in the registered `application/geopackage+sqlite3` |
| Required parameters | none |
| Optional parameters | none |
| Encoding considerations | binary |
| Security considerations | section 9, and those of `application/vnd.sqlite3` |
| Interoperability considerations | R1–R13; the conformance suite (8.4) |
| Published specification | this document |
| Applications that use this media type | apps that keep documents in containers (R2) |
| Magic number | `SQLite format 3` and a zero byte at offset 0; `AMQ1` (0x414D5131) at offset 68 (R1) |
| File extension | `.amqhora`, or an app's own (R2) |
| Fragment identifier considerations | none defined |
| Intended usage | COMMON |
| Restrictions on usage | none |
| Change controller | the maintainers of this specification |

An app's own document type (`meta.document_type`, R2) is the app's to
register.

## 12. References

### 12.1 Normative references

- [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119) and [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174): requirement levels (BCP 14)
- [SQLite Database File Format](https://sqlite.org/fileformat2.html), [PRAGMA statements](https://sqlite.org/pragma.html), [STRICT Tables](https://sqlite.org/stricttables.html), [Foreign Keys](https://sqlite.org/foreignkeys.html), [Limits](https://sqlite.org/limits.html)
- [SQLite Archive Files](https://sqlite.org/sqlar.html)
- [ZIP specification (PKWARE APPNOTE)](https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT), [RFC 1951: DEFLATE](https://www.rfc-editor.org/rfc/rfc1951), [RFC 1950: ZLIB](https://www.rfc-editor.org/rfc/rfc1950) (the compression of SQLite Archives)
- [RFC 3629: UTF-8](https://www.rfc-editor.org/rfc/rfc3629), [RFC 8259: JSON](https://www.rfc-editor.org/rfc/rfc8259), [RFC 8785: JSON Canonicalization Scheme](https://www.rfc-editor.org/rfc/rfc8785)
- [RFC 9562: UUIDs, including UUIDv7](https://www.rfc-editor.org/rfc/rfc9562)
- [RFC 6838: Media type specifications](https://www.rfc-editor.org/rfc/rfc6838)
- [FIPS 180-4: SHA-256](https://csrc.nist.gov/pubs/fips/180-4/upd1/final), [RFC 2104: HMAC](https://www.rfc-editor.org/rfc/rfc2104), [RFC 5869: HKDF](https://www.rfc-editor.org/rfc/rfc5869)
- [RFC 9106: Argon2](https://www.rfc-editor.org/rfc/rfc9106)
- [RFC 8439: ChaCha20 and Poly1305](https://www.rfc-editor.org/rfc/rfc8439), and [XChaCha20-Poly1305, draft-irtf-cfrg-xchacha-03](https://datatracker.ietf.org/doc/html/draft-irtf-cfrg-xchacha-03) (an expired draft; libsodium implements this construction)
- [RFC 8032: Ed25519](https://www.rfc-editor.org/rfc/rfc8032)

### 12.2 Informative references

**SQLite**
- [SQLite As An Application File Format](https://sqlite.org/appfileformat.html)
- [35% Faster Than The Filesystem](https://sqlite.org/fasterthanfs.html)
- The SQLite shell's [archive support](https://sqlite.org/cli.html#sqlite_archive_support)
- [SQLite shell source (`shell.c.in`, version 3.38.0)](https://github.com/sqlite/sqlite/blob/version-3.38.0/src/shell.c.in), how `sqlite3 -A` stores folders and links
- [`sqlite3_table_column_metadata()`](https://sqlite.org/c3ref/table_column_metadata.html), why a `sqlar` view is rejected
- [Defense Against The Dark Arts](https://sqlite.org/security.html)
- [How To Corrupt An SQLite Database File](https://sqlite.org/howtocorrupt.html)
- [Incremental blob I/O](https://sqlite.org/c3ref/blob_open.html)
- [SQLite Over A Network](https://sqlite.org/useovernet.html)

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
- [Automerge](https://automerge.org/), [Yjs](https://yjs.dev/), [OCFL](https://ocfl.io/), [HDF5](https://www.hdfgroup.org/solutions/hdf5/), [Zarr](https://zarr.dev/)
- [Unicode normalization forms (UAX #15)](https://unicode.org/reports/tr15/)
- [IANA: `application/vnd.sqlite3`](https://www.iana.org/assignments/media-types/application/vnd.sqlite3) and [`application/geopackage+sqlite3`](https://www.iana.org/assignments/media-types/application/geopackage+sqlite3)
- [RFC 3552: Guidelines for security considerations](https://www.rfc-editor.org/rfc/rfc3552), [RFC 6973: Privacy considerations](https://www.rfc-editor.org/rfc/rfc6973)

**Encryption and signatures**
- [SQLCipher](https://www.zetetic.net/sqlcipher/), [SQLite Encryption Extension (SEE)](https://sqlite.org/see/)
- [libsodium](https://doc.libsodium.org/), [minisign](https://jedisct1.github.io/minisign/)
- [RFC 5652: CMS](https://www.rfc-editor.org/rfc/rfc5652), for the planned `cms` signatures (2.10)
- [RFC 4231: HMAC-SHA-256 test vectors](https://www.rfc-editor.org/rfc/rfc4231)
- [age](https://age-encryption.org/)

## Appendix A: The schema

This appendix is normative. Generated from `schema/amqhora-1.sql` by
`make schema-sync`; edit that file, not this copy.

<!-- schema:begin -->
```sql
-- Amqhora container format, schema version 1.
-- Canonical source. SPECIFICATION.md and the implementations embed copies: run `make schema-sync`.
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
-- Optimisation only: subtree walks and the foreign key checks on parent_id and head_version_id. A file without
-- these two is still a container (R9); `check` reports them missing and `repair` adds them.
CREATE INDEX        nodes_parent      ON nodes(parent_id);
CREATE INDEX        nodes_head        ON nodes(head_version_id);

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
  media_type  TEXT    NOT NULL CHECK (                                  -- per version: an avatar may go from JPEG to PNG
                        length(CAST(media_type AS BLOB)) <= 255
                        AND media_type GLOB '[A-Za-z0-9]*/[A-Za-z0-9]*'),
  comment     ANY CHECK (comment IS NULL OR typeof(comment) = 'blob'    -- optional; BLOB = sealed
                         OR (typeof(comment) = 'text' AND length(CAST(comment AS BLOB)) <= 65536)),
  created_by  ANY CHECK (created_by IS NULL OR typeof(created_by) = 'blob'  -- optional, e.g. 'Jane Doe <jane@example.com>'
                         OR (typeof(created_by) = 'text' AND length(CAST(created_by AS BLOB)) <= 1024)),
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

-- Free-form properties per node, e.g. title, description, purpose, tags (SPECIFICATION 2.8). Whole-container ones
-- belong in container_properties.
CREATE TABLE node_properties (
  node_id BLOB NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
  key     TEXT NOT NULL CHECK (length(CAST(key AS BLOB)) BETWEEN 1 AND 255),
  value   ANY CHECK (typeof(value) <> 'text' OR length(CAST(value AS BLOB)) <= 65536),  -- TEXT; BLOB reserved for sealed values
  PRIMARY KEY (node_id, key)
) STRICT, WITHOUT ROWID;

-- What each app-defined table (x_…, cache_…) is for: read by people, tools and LLMs (SPECIFICATION 5, R12).
CREATE TABLE extension_tables (
  name       TEXT PRIMARY KEY CHECK ((name GLOB 'x_?*' OR name GLOB 'cache_?*')
                                     AND name NOT GLOB '*[^a-z0-9_]*'
                                     AND length(CAST(name AS BLOB)) <= 255),
  purpose    TEXT NOT NULL CHECK (length(CAST(purpose AS BLOB)) BETWEEN 1 AND 65536),  -- what it holds, how to use it
  owner      TEXT CHECK (owner IS NULL OR length(CAST(owner AS BLOB)) BETWEEN 1 AND 1024),  -- the app that maintains it
  changed_at INTEGER NOT NULL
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
  label       TEXT    CHECK (length(CAST(label AS BLOB)) <= 1024),      -- e.g. 'user password', 'app key'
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
  signer      TEXT    CHECK (length(CAST(signer AS BLOB)) <= 1024),     -- display name
  public_key  BLOB,                                                     -- ed25519: 32 bytes; cms: in the signature
  payload     BLOB    NOT NULL,                                         -- the exact signed bytes (RFC 8785 JSON)
  signature   BLOB    NOT NULL,                                         -- ed25519: 64 bytes; cms: detached SignedData (DER)
  created_at  INTEGER NOT NULL,
  CHECK ((scope = 'version') = (version_id IS NOT NULL)),
  CHECK (scheme <> 'ed25519' OR (public_key IS NOT NULL AND length(public_key) = 32 AND length(signature) = 64))
) STRICT;

CREATE INDEX signatures_version ON signatures(version_id);

-- IDs of hard-deleted nodes and versions, so a merge cannot bring them back.
-- A version's tombstone keeps its file and version string: strings are never reused.
CREATE TABLE tombstones (
  id         BLOB    PRIMARY KEY CHECK (length(id) = 16),
  kind       TEXT    NOT NULL CHECK (kind IN ('node', 'version')),
  node_id    BLOB,                                                      -- versions only: the file
  version    TEXT,                                                      -- versions only: the version string
  CHECK ((kind = 'version') = (node_id IS NOT NULL AND version IS NOT NULL)),
  CHECK (kind = 'version' OR (node_id IS NULL AND version IS NULL))
) STRICT, WITHOUT ROWID;

CREATE INDEX tombstones_node ON tombstones(node_id) WHERE node_id IS NOT NULL;
-- Optimisation only, like nodes_parent and nodes_head: the version strings a write must not reuse. A file may lack
-- it; `repair` adds it.
CREATE INDEX tombstones_version ON tombstones(node_id, version) WHERE node_id IS NOT NULL;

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

-- Versions keep what they are. Changes allowed: deleted_at (the version trash), parent_id
-- (pruning), version (a merge renumbers a duplicate), and sealing, which stores the same
-- content keyed (blob_hash of a sealed blob) with comment and author sealed (BLOB).
CREATE TRIGGER versions_immutable BEFORE UPDATE OF id, node_id, blob_hash, media_type,
                                                   comment, created_by, created_at ON versions
WHEN NEW.id IS NOT OLD.id OR NEW.node_id IS NOT OLD.node_id
  OR NEW.media_type IS NOT OLD.media_type OR NEW.created_at IS NOT OLD.created_at
  OR (NEW.blob_hash IS NOT OLD.blob_hash
      AND (SELECT encryption FROM blobs WHERE hash = NEW.blob_hash) IS NULL)
  OR (NEW.comment IS NOT OLD.comment AND typeof(NEW.comment) <> 'blob')
  OR (NEW.created_by IS NOT OLD.created_by AND typeof(NEW.created_by) <> 'blob')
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
  INSERT OR REPLACE INTO tombstones VALUES (OLD.id, 'node', NULL, NULL);
END;

CREATE TRIGGER versions_tombstone AFTER DELETE ON versions
BEGIN
  INSERT OR REPLACE INTO tombstones VALUES (OLD.id, 'version', OLD.node_id, OLD.version);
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

-- Branch tips: live versions without live descendants (versions in the trash are looked through).
CREATE VIEW version_tips AS
WITH RECURSIVE below(id, top) AS (
  SELECT id, parent_id FROM versions WHERE parent_id IS NOT NULL
  UNION SELECT c.id, below.top FROM versions c JOIN below ON c.parent_id = below.id
)
SELECT v.* FROM versions v
WHERE v.deleted_at IS NULL
  AND NOT EXISTS (SELECT 1 FROM below JOIN versions d ON d.id = below.id
                  WHERE below.top = v.id AND d.deleted_at IS NULL);
```
<!-- schema:end -->

## Appendix B: Prior art and alternatives

This appendix is informative.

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
| SQLCipher | Everything must be hidden, including names, structure and sizes (usable on top, 2.11) |

## Appendix C: Credits and kudos

This appendix is informative.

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

## Appendix D: Document history

This appendix is informative.

| Draft | Date | Changes |
|---|---|---|
| 1 | 19 December 2026 | First published draft, schema version 1 |
