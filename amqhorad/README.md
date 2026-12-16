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
amqhorad --data ./buckets --listen 0.0.0.0:443 \
  --tls-cert fullchain.pem --tls-key privkey.pem    # https://
```

| Option | Environment | Meaning |
|---|---|---|
| `--data FOLDER` | `AMQHORAD_DATA` | The folder of the containers; made if missing |
| `--listen ADDRESS` | `AMQHORAD_LISTEN` | Where to listen; default `127.0.0.1:9000`, port 0 picks a free one |
| `--access-key KEY` | `AMQHORAD_ACCESS_KEY` | The access key every request is signed with |
| `--secret-key SECRET` | `AMQHORAD_SECRET_KEY` | Its secret key |
| `--config FILE` | `AMQHORAD_CONFIG` | Accounts and the passwords of encrypted buckets ("Accounts and encrypted buckets" below) |
| `--anonymous` | | Serve without keys. Needed when no keys are given, so that this is never an accident; not together with accounts |
| `--sql` | `AMQHORAD_SQL` | Serve SQL at `/sql/BUCKET` (off by default) |
| `--no-wal` | `AMQHORAD_NO_WAL` | Keep the containers in the rollback journal while the server runs. By default they are in WAL mode, so that readers and the one writer do not wait for each other, and each is switched back when the server stops (R6). Without WAL, uploads next to SQL writes wait for seconds |
| `--full-sync BOOL` | `AMQHORAD_FULL_SYNC` | Whether each commit waits until it is on the disk itself (default `true` on macOS). A plain `fsync` on macOS stops at the drive's cache, so a power failure can lose commits the server confirmed; a full sync takes milliseconds instead. Other systems ignore it |
| `--tls-cert FILE`, `--tls-key FILE` | `AMQHORAD_TLS_CERT`, `AMQHORAD_TLS_KEY` | Serve HTTPS with this certificate chain and its private key, PEM files both (as Let's Encrypt issues them); both or neither. They are read once at start, so a renewed certificate needs a restart |
| `--readers N` | `AMQHORAD_READERS` | How many more connections each bucket opens for reads (default 4): a container has one connection behind one lock, so reads on it would wait for each other. They open in the background after the bucket opens |

On start it prints `amqhorad listening on http://ADDRESS` (or `https://`);
Ctrl-C stops it after the requests in progress. `RUST_LOG=amqhorad=debug`
logs more.

### TLS

Keys, passwords and content cross the network, so serve anything beyond
`127.0.0.1` over HTTPS: with `--tls-cert` and `--tls-key`, or behind a
reverse proxy that holds the certificate and renews it by itself. With its
own TLS the server speaks TLS 1.2 and 1.3 and HTTP/1.1, and gives each
handshake 10 seconds in a task of its own, so a client that stalls in one
keeps no one else waiting.

Behind a proxy, three things matter:

- **Pass the `Host` header unchanged.** S3 clients sign it, and the server
  checks the signature against the `Host` it receives.
- **Stream request bodies, and do not cap their size.** Uploads can be large,
  and a proxy that buffers them first doubles the disk use and the wait.
- **Keep the server on `127.0.0.1`**, so that only the proxy reaches it.

Caddy does all three by default:

```
files.example.org {
    reverse_proxy 127.0.0.1:9000
}
```

With nginx:

```nginx
location / {
    proxy_pass http://127.0.0.1:9000;
    proxy_set_header Host $http_host;
    client_max_body_size 0;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_http_version 1.1;
}
```

## Accounts and encrypted buckets

The keys on the command line are one account that may do everything. A
configuration file in TOML adds more, and gives buckets a password:

```toml
[[accounts]]
access_key = "app"
secret_key_file = "app.secret"   # or secret_key = "…"
buckets = ["docs", "team-*"]     # default: every bucket ("*")

[[accounts]]
access_key = "reader"
secret_key = "a long random secret"
buckets = ["docs"]
read_only = true

[buckets.docs]
password_file = "docs.password"  # or password = "…"
```

File names are relative to the configuration file's folder; a trailing line
break is not part of the secret. Unknown keys are errors, and no two
accounts may share an access key or a secret key (a bearer token names its
account by the secret alone).

| An account | May |
|---|---|
| `buckets` | Use the buckets named, and those that match a pattern ending in `*`. Others do not exist for it: ListBuckets and the WebDAV root leave them out, and S3 answers `AccessDenied` |
| `read_only = true` | GET, HEAD and listings over S3; GET, HEAD, OPTIONS and PROPFIND over WebDAV; SQL that only reads (anything else fails as the guard's refusals do). No bucket creation |
| Otherwise | Everything in its buckets, creating buckets that match its patterns included. CopyObject needs the right to use the source's bucket as well |

A Hrana stream belongs to the account that began it: another account's
request with its baton fails.

A bucket with a password is encrypted (SPECIFICATION.md, section 2): the
server unlocks it when it opens it, and seals the names and the content of
everything written from then on. A new bucket, or a plain container that is
given a password, gets it as its first key, labelled `amqhorad`. A container
with keys must be unlocked by the password; if it is not, the bucket's
requests fail and the log says why. Without the password, the server serves
only what is plain in it.

What stays readable in an encrypted bucket's file:

- Sizes, times, the tree's shape, and media types (as the format leaves
  them).
- No MD5 is stored, since it would tell whether a guess of the content is
  right: the ETag is the keyed hash of the content instead, and so not the
  MD5 that some clients compare with the content they sent.
- Headers and user metadata would be stored in plain text, so a write that
  gives any (`x-amz-meta-*`, `Cache-Control`, …) fails with
  `NotImplemented`; the same write without them works.
- Nothing of the content waits in plain text. Multipart parts in
  `<data>/.amqhorad/uploads/` are sealed in chunks of 64 KiB with
  XChaCha20-Poly1305, under a key derived from the bucket's password with
  Argon2id and a salt in `<data>/.amqhorad/keys/`, so that they survive a
  restart with the same password; a part's ETag is a keyed hash, not its
  MD5. The spool files of WebDAV uploads and of copies are sealed under a
  random key that only the server's memory holds.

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
| `x-amz-meta-*`, `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires` | Kept with the version in the server's table `x_amqhorad_headers` and returned by GET and HEAD as given. User metadata is limited to 2 KiB (`MetadataTooLarge`). CopyObject copies them, or with `MetadataDirective: REPLACE` takes the request's; a multipart upload takes them when it begins. WebDAV writes none |
| ETag | The MD5 of the content, or for a multipart upload the MD5 of the parts' MD5s with `-N`. The server keeps it in its own table `x_amqhorad_objects`. A version that another program wrote gets the first half of its SHA-256 instead |
| Version ID | The version's ID |
| DELETE | Moves the file to the trash. The answer is a delete marker whose version ID is the file's ID |
| DELETE with a version ID | Moves that version to the trash. If it was the current one, the one before becomes current; if it was the only one, the file goes to the trash |
| DELETE of a delete marker | Takes the file out of the trash. If its folder is in the trash too, the file goes into folders made again at its old key |
| DeleteBucket | Only if nothing is outside the trash; the container file and its trash go |
| A key under a WebDAV lock | Every write to it is refused with `Locked` (423): PUT, DELETE, a copy onto it, CompleteMultipartUpload, its entry in DeleteObjects. S3 sends no lock token, so it cannot hold the lock; reads go on |

A GET of a whole object checks the content against its hash while it is
sent, and holds back the last byte until the check passes: damaged content
ends the response short of its length, so the client sees a failed
download, not wrong bytes. A range is not checked, as in the library.

Writes that arrive at the same time share commits (group commit): a PUT
returns only once its version, and its ETag with it, is on the disk, but
many PUTs need only one sync between them. SQL writes in autocommit group
the same way (see "SQL").

Supported: ListBuckets, CreateBucket, HeadBucket, DeleteBucket; PutObject,
GetObject (ranges), HeadObject, DeleteObject, DeleteObjects, CopyObject;
ListObjects and ListObjectsV2 (prefix, delimiter, pages, `start-after`,
URL encoding); `If-Match`, `If-None-Match`, `If-Modified-Since` and
`If-Unmodified-Since` on reads, `If-Match` and `If-None-Match` on writes
and deletes; multipart uploads with UploadPartCopy, ListParts and
ListMultipartUploads; Get/PutBucketVersioning and ListObjectVersions (both
listings with prefix, delimiter, key and ID markers, pages); SigV4 headers
and presigned URLs.

Two things differ from S3:

- **Versioning is always on**, because a container keeps versions anyway.
  PutBucketVersioning accepts `Enabled` and refuses `Suspended`.
- **A key cannot be both an object and a prefix.** If `a` is an object, a
  write of `a/b` fails with `ObjectConflict` (409), and the other way round.

Not supported: policies, ACLs, tagging, lifecycle rules.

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
| LOCK, UNLOCK | Locks kept in `<data>/.amqhorad/locks.json`, so that they survive a restart; one whose timeout has run out no longer counts |

A MOVE or COPY of a file onto an existing file (`Overwrite: T`) writes the
source's content as a new version of that file, which keeps its history
and its locks; a MOVE then moves the source to the trash. So an editor
that saves by writing a temporary file and moving it onto the document
adds a version, as a PUT does. A lock on the destination needs its token
in the `If` header. Onto a folder, or from one, the destination goes to the
trash first, as WebDAV has it.

A lock covers its path, and with `Depth: infinity` everything below it. S3
writes respect it (see the S3 table); SQL writes do not, since SQL sees rows,
not paths.

## SQL

With `--sql`, each bucket is also a database for the app's own tables, over
Hrana, the protocol of libSQL and Turso (versions 1 to 3, JSON), over HTTP
and over WebSocket. So libSQL clients connect unchanged:

```text
http://127.0.0.1:9000/sql/docs     the tables in docs.amqhora, over HTTP
ws://127.0.0.1:9000/sql/docs       the same over WebSocket (libsql:// URLs)
```

Over HTTP, clients send the secret key as the auth token (`Authorization:
Bearer …`), or Basic authentication as for WebDAV; over WebSocket, as the
token of their `hello`. With `@libsql/client`:

```js
const db = createClient({ url: "http://127.0.0.1:9000/sql/docs", authToken: "mysecret" });
await db.execute("CREATE TABLE x_notes (id INTEGER PRIMARY KEY, body TEXT)");
```

| Hrana | Supported |
|---|---|
| `execute`, `batch` (with conditions), `sequence`, `describe` | Yes |
| `store_sql`, `close_sql`, `get_autocommit`, `close` | Yes |
| Streams (the baton): interactive transactions over several requests | Yes; a stream idle for 10 s ends and its transaction rolls back |
| Cursors (`/v3/cursor`; `open_cursor`, `fetch_cursor` over WebSocket) | Yes; rows are sent as they are read, so a large result never waits whole in memory |
| WebSocket | Yes; its streams and stored SQL end with the socket, and a transaction left open rolls back |
| Protobuf encodings (`hrana3-protobuf`) | No |

Pipelines that only write rows (`INSERT`, `UPDATE`, `DELETE`, `REPLACE`,
judged by the first word of each statement) wait for each other briefly
and run together in one transaction: one sync of the disk for all of them.
That holds in autocommit and for a transaction that ends in the batch that
begins it, as libSQL clients send a write transaction (`BEGIN` first, then
the writes and `COMMIT`, last a `ROLLBACK` unless in autocommit). Each
pipeline still gets its own results, as if it had run alone: its
transaction is a savepoint of the group's, a statement that fails is undone
alone, a broken deferred foreign key fails the `COMMIT` (or the statement
in autocommit) as SQLite's own commit would, and a pipeline answers only
after the group's commit. Everything else (a transaction left open for
later pipelines, a change to the schema, reads) runs alone.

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
| `lib.rs` | The configuration, the HTTP router and TLS, as a library, so that the tests start a server in their own process |
| `config.rs`, `access.rs` | The configuration file; accounts, and what each may do over S3, WebDAV and SQL |
| `store.rs` | The data folder: one container file per bucket, opened once and kept open, with its read connections and its write queue |
| `objects.rs` | Objects independent of the protocol: a key is a path, an object a file, a write a new version; folders made and removed on the way |
| `versions.rs` | Versions as S3 sees them, delete markers included |
| `listing.rs` | Listings in byte order, common prefixes, pages |
| `conditions.rs` | `If-Match` and its siblings (RFC 9110, section 13) |
| `multipart.rs` | Multipart uploads, kept in `<data>/.amqhorad/uploads/` |
| `sealed_spool.rs` | Temporary files of encrypted buckets, sealed in chunks |
| `locks.rs` | WebDAV locks, kept in `<data>/.amqhorad/locks.json`; S3 writes check them |
| `s3.rs`, `dav.rs` | The S3 and WebDAV personalities: map each request onto the layer above |
| `sql.rs`, `sql/ws.rs` | Hrana over HTTP and over WebSocket, streams with their own connections, cursors, the guard |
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
