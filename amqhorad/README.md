# amqhorad (server)

`amqhorad` serves the [Amqhora](../README.md) containers of a folder over S3
and WebDAV, and with `--sql` the app's own tables in them over SQL. Each
container file `<bucket>.amqhora` is one bucket, under `/dav/` one
top-level folder, and under `/sql/` one database. It is built on the
[Rust library](../impl/rust/README.md) and keeps every container open while
it runs.

## Install and run

From the repository root:

```sh
make amqhorad-build    # amqhorad/target/release/amqhorad
```

```sh
export AMQHORAD_ACCESS_KEY=mykey AMQHORAD_SECRET_KEY=mysecret
amqhorad --data ./buckets                     # http://127.0.0.1:9000
amqhorad --data ./buckets --listen 0.0.0.0:9000
amqhorad --data ./buckets --anonymous         # no keys: anyone who reaches it may write
```

| Option | Environment | Meaning |
|---|---|---|
| `--data FOLDER` | `AMQHORAD_DATA` | The folder of the containers; made if missing |
| `--listen ADDRESS` | `AMQHORAD_LISTEN` | Where to listen; default `127.0.0.1:9000`, port 0 picks a free one |
| `--access-key KEY` | `AMQHORAD_ACCESS_KEY` | The access key every request is signed with |
| `--secret-key SECRET` | `AMQHORAD_SECRET_KEY` | Its secret key |
| `--anonymous` | | Serve without keys. Needed when no keys are given, so that this is never an accident |
| `--sql` | `AMQHORAD_SQL` | Serve SQL at `/sql/BUCKET` (off by default) |
| `--no-wal` | `AMQHORAD_NO_WAL` | Keep the containers in the rollback journal while the server runs. By default they are in WAL mode, so that readers and the one writer do not wait for each other, and each is switched back when the server stops (R6). Without WAL, uploads next to SQL writes wait for seconds |
| `--readers N` | `AMQHORAD_READERS` | How many more connections each bucket opens for reads (default 4): a container has one connection behind one lock, so reads on it would wait for each other. They open in the background after the bucket opens |

On start it prints `amqhorad listening on http://ADDRESS`; Ctrl-C stops it
after the requests in progress. `RUST_LOG=amqhorad=debug` logs more.

It speaks plain HTTP. Put it behind a reverse proxy for TLS (📐 TLS of its
own).

## S3

Point any S3 client at the address, path-style, with the keys and any
region:

```sh
aws --endpoint-url http://127.0.0.1:9000 s3 mb s3://docs
aws --endpoint-url http://127.0.0.1:9000 s3 cp report.pdf s3://docs/2026/report.pdf
aws --endpoint-url http://127.0.0.1:9000 s3api list-object-versions --bucket docs
```

| S3 | In the container |
|---|---|
| Bucket `docs` | The file `docs.amqhora` in the data folder. A container already there is a bucket if its name is a valid bucket name (`dav` is reserved) |
| Key `a/b/c.txt` | The file `c.txt` in the folders `a` and `b`. Each part of a key must be a name the format allows: no empty part, no `.` or `..`, no control characters, at most 255 bytes |
| Folders on the way | Made by the write, and removed again when a delete leaves them empty |
| Key `a/b/` with no content | The folder `a/b` itself, which stays when it is empty |
| PUT, CopyObject, CompleteMultipartUpload | A new version of the file; every version is kept |
| `Content-Type` | The version's media type; one the format refuses becomes `application/octet-stream` |
| ETag | The MD5 of the content, or for a multipart upload the MD5 of the parts' MD5s with `-N`. The server keeps it in its own table `x_amqhorad_objects`. A version that another program wrote gets the first half of its SHA-256 instead |
| Version ID | The version's ID |
| DELETE | Moves the file to the trash. The answer is a delete marker whose version ID is the file's ID |
| DELETE with a version ID | Moves that version to the trash. If it was the current one, the one before becomes current; if it was the only one, the file goes to the trash |
| DELETE of a delete marker | Takes the file out of the trash. If its folder is in the trash too, the file goes into folders made again at its old key |
| DeleteBucket | Only if nothing is outside the trash; the container file and its trash go |

Supported: ListBuckets, CreateBucket, HeadBucket, DeleteBucket; PutObject,
GetObject (ranges), HeadObject, DeleteObject, DeleteObjects, CopyObject;
ListObjects and ListObjectsV2 (prefix, delimiter, pages, `start-after`,
URL encoding); `If-Match`, `If-None-Match`, `If-Modified-Since` and
`If-Unmodified-Since` on reads, `If-Match` and `If-None-Match` on writes
and deletes; multipart uploads with UploadPartCopy, ListParts and
ListMultipartUploads; Get/PutBucketVersioning and ListObjectVersions;
SigV4 headers and presigned URLs.

Two things differ from S3:

- **Versioning is always on**, because a container keeps versions anyway.
  PutBucketVersioning accepts `Enabled` and refuses `Suspended`.
- **A key cannot be both an object and a prefix.** If `a` is an object, a
  write of `a/b` fails with `ObjectConflict` (409), and the other way round.

Not supported (📐 in [TODO.md](../TODO.md)): encrypted containers (only
what is plain is served), user metadata (`x-amz-meta-*`), paging of
ListObjectVersions and ListMultipartUploads, more than one key pair,
policies, ACLs, tagging, lifecycle rules.

Multipart parts wait in `<data>/.amqhorad/uploads/` until the upload is
complete or aborted. A restart keeps them.

## WebDAV

```text
http://127.0.0.1:9000/dav/          the buckets
http://127.0.0.1:9000/dav/docs/     the root folder of docs.amqhora
```

Log in with the access key as user and the secret key as password (Basic
authentication). Finder (Go › Connect to Server), Windows Explorer (Map
network drive) and tools such as `rclone` and `cadaver` work.

| WebDAV | In the container |
|---|---|
| MKCOL `/dav/name` | Creates the bucket `name` |
| MKCOL in a bucket | Creates a folder; it stays when it is empty |
| PUT | A new file, or a new version of the file. The media type comes from the existing version or from the name's extension. The folder must exist (409 otherwise) |
| DELETE | Moves the file or folder to the trash. A bucket cannot be deleted over WebDAV |
| MOVE in a bucket | Moves or renames the node; its history comes along |
| MOVE to another bucket | A copy of the current version, then a delete |
| COPY | A new file with the current version's content |
| LOCK, UNLOCK | Locks held in memory while the server runs |

A MOVE or COPY with `Overwrite: T` onto an existing file first moves that
file to the trash, as `dav-server` does it (📐 a new version of it instead).

## SQL

With `--sql`, each bucket is also a database for the app's own tables, over
Hrana, the HTTP protocol of libSQL and Turso (versions 2 and 3, JSON). So
libSQL clients connect unchanged:

```text
http://127.0.0.1:9000/sql/docs     the tables in docs.amqhora
```

Clients send the secret key as the auth token (`Authorization: Bearer …`),
or Basic authentication as for WebDAV. With `@libsql/client`:

```js
const db = createClient({ url: "http://127.0.0.1:9000/sql/docs", authToken: "mysecret" });
await db.execute("CREATE TABLE x_notes (id INTEGER PRIMARY KEY, body TEXT)");
```

| Hrana | Supported |
|---|---|
| `execute`, `batch` (with conditions), `sequence` | Yes |
| `store_sql`, `close_sql`, `get_autocommit`, `close` | Yes |
| Streams (the baton): interactive transactions over several requests | Yes; a stream idle for 10 s ends and its transaction rolls back |
| `describe`, cursors, WebSocket | No |

The core tables belong to the library, so a guard (SQLite's authorizer)
stands between SQL and them:

- Writes go only to the app's tables, named `x_…` or `cache_…` (R12). The
  core tables can be read, apart from `encryption_keys`.
- No triggers, views, temporary objects, attached databases, extensions,
  or pragmas that change settings. Virtual tables only with `fts5`.
- A table whose foreign key to a core table breaks R12 (not to its primary
  key, or without `ON DELETE CASCADE`) is refused and leaves nothing behind.
- New tables are registered in `extension_tables`, so `check` finds nothing
  wrong with them.

A file that S3 or WebDAV deletes and that the trash later purges takes the
rows that point at it with it, through the foreign key. The tables are not
encrypted, also in an encrypted container (SPECIFICATION 2.14).

All requests to a bucket share its one writer (SQLite's lock): an upload's
commit, a WebDAV save and an SQL write wait for each other. Long
transactions held in a stream block the others, until the stream ends.

## Working with other programs

The server keeps each container open. Other programs may open it at the
same time, as SPECIFICATION.md describes ("Writing app tables through your
own connection"). A file one of them made read-only or non-deletable gives
`AccessDenied` (403).

Back up a container in use with `amqhora backup FILE` from the
[command line](../cli/README.md). Copying the file while the server writes
to it is not safe.

## How it is built

Three protocols ("personalities") sit on one layer that knows objects and
buckets, and that layer on the Rust library. The library's calls block;
the server is async (`tokio`), so content crosses between the two in
pieces through `streams.rs`.

```mermaid
flowchart TD
  s3["s3.rs (s3s)"] --> objects
  dav["dav.rs (dav-server)"] --> objects
  sql["sql.rs (Hrana, guard)"] --> store
  objects["objects.rs, versions.rs, listing.rs,<br/>conditions.rs, multipart.rs"] --> store["store.rs<br/>one open container per bucket"]
  store --> lib["impl/rust"]
  objects -. "content" .-> streams["streams.rs"] --> lib
```

| File | What it does |
|---|---|
| `main.rs` | Options and start-up of the binary |
| `lib.rs` | The configuration and the HTTP router, as a library, so that the tests start a server in their own process |
| `store.rs` | The data folder: one container file per bucket, opened once and kept open, with its read connections and its write queue |
| `objects.rs` | Objects independent of the protocol: a key is a path, an object a file, a write a new version; folders made and removed on the way |
| `versions.rs` | Versions as S3 sees them, delete markers included |
| `listing.rs` | Listings in byte order, common prefixes, pages |
| `conditions.rs` | `If-Match` and its siblings (RFC 9110, section 13) |
| `multipart.rs` | Multipart uploads, kept in `<data>/.amqhorad/uploads/` |
| `s3.rs`, `dav.rs` | The S3 and WebDAV personalities: map each request onto the layer above |
| `sql.rs` | Hrana over HTTP, streams with their own connections, the guard |
| `streams.rs` | Bridges between the library's blocking reads and writes and async bodies |

A change of behaviour that the format defines (what a write or a delete
does to the tree) belongs in the library, through the Lean model first
([CLAUDE.md](../CLAUDE.md)). The server decides only how S3, WebDAV and
Hrana map onto it.

## Tests

```sh
make amqhorad-test   # S3 through the AWS SDK for Rust, WebDAV and SQL over HTTP, the binary
make amqhorad-lint   # cargo fmt --check and clippy
```

Each test starts a server on a free port with a temporary data folder.

`bench/` holds a load test against sqld (the Turso server) and MinIO, with
the last results: [bench/README.md](bench/README.md). It is not part of
`make check`.
