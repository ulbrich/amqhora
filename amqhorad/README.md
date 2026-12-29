# Amqhorad Server

With `amqhorad` you can serve [Amqhora](../README.md) containers of a folder over S3
and WebDAV (both on unless `--s3 false` or `--dav false` turns them off),
and with `--sql` the app's own tables in them over SQL. With `--sync`, copies
of the containers on other computers stay in step with them. Each
container file `<bucket>.amqhora` is one bucket, under `/dav/` one
top-level folder, and under `/sql/` one database. Buckets listed in
`[artefacts]` are optionally served as static pages under `/artefacts/`, without
keys ("Artefacts over HTTP"). It is built on the
[Rust library](../impl/rust/README.md) and keeps every container open while
it runs.

| Path | Serves |
|---|---|
| `/dav/…` | WebDAV ("WebDAV"), unless `--dav false` |
| `/sql/BUCKET` | SQL over Hrana, with `--sql` or `--sql true` ("SQL") |
| `/sync/BUCKET` | Copies of the container elsewhere, with `--sync` or `--sync true` ("Sync") |
| `/artefacts/BUCKET/…` | Static pages, read-only and without keys, for the buckets listed in `[artefacts]` ("Artefacts over HTTP") |
| Everything else | S3, path-style ("S3"), unless `--s3 false` |

Each of the five can be off; a path whose endpoint is off gets 404, and the
prefixes `/dav`, `/sql`, `/sync` and `/artefacts` never reach S3. With all five off
the server does not start.

## Install and run

From the repository root:

```sh
make amqhorad-install                     # into ~/bin
make amqhorad-install PREFIX=/usr/local   # into /usr/local/bin
make amqhorad-build                       # only build: amqhorad/target/release/amqhorad
make amqhorad-uninstall                   # remove it again (same PREFIX)
```

`make amqhorad-install` builds with `cargo build --release --locked`, so the
versions in `amqhorad/Cargo.lock` are used, and copies the binary into
`PREFIX/bin` (`PREFIX` is your home folder unless you give one), as `make
cli-install` does for the command line. It says so when that folder is not
on your `PATH`.

```sh
export AMQHORAD_ACCESS_KEY=mykey AMQHORAD_SECRET_KEY=mysecret
amqhorad --data ./buckets                     # http://127.0.0.1:9000
amqhorad --data ./buckets --listen 0.0.0.0:9000 --sql
amqhorad --data ./buckets --config amqhorad.toml
amqhorad --data ./buckets --s3 false          # WebDAV only
amqhorad --data ./buckets --s3 false --dav false --config site.toml   # only [artefacts], no keys needed
```

On start it prints `amqhorad listening on http://ADDRESS` on standard
output. Ctrl-C (SIGINT) or SIGTERM, which systemd and Docker send, stops it
after the requests in progress; then it closes every container, waiting up
to 10 seconds for each, and each goes back to the rollback journal (R6) and
leaves no `-wal` or `-shm` file. A server that is killed (SIGKILL, a crash)
loses nothing committed either, but its containers keep those files until a
program opens and closes them again.

The log goes to standard error. Without `RUST_LOG` it shows errors only;
`RUST_LOG=warn` adds the warnings this guide mentions (two files with one
bucket name, a version written plain), `RUST_LOG=amqhorad=debug` more.

A wrong option or configuration file, missing keys, or two accounts that
share an access key or a secret key stop it with exit status 2 and a
message; a data folder it cannot use or an address it cannot listen on,
with exit status 1.

### Options

Eight things are given when the server starts; everything else is in an
optional configuration file.

| Option | Environment | Meaning |
|---|---|---|
| `--data FOLDER` | `AMQHORAD_DATA` | The folder of the containers; made if missing |
| `--listen ADDRESS` | `AMQHORAD_LISTEN` | Where to listen; default `127.0.0.1:9000`, port 0 picks a free one |
| `--s3 BOOL` | `AMQHORAD_S3` | Serve S3; default `true`, `--s3 false` turns it off |
| `--dav BOOL` | `AMQHORAD_DAV` | Serve WebDAV at `/dav/`; default `true`, `--dav false` turns it off |
| `--sql BOOL` | `AMQHORAD_SQL` | Serve SQL at `/sql/BUCKET`; default `false`, `--sql` or `--sql true` turns it on |
| `--sync BOOL` | `AMQHORAD_SYNC` | Serve `/sync/BUCKET`; default `false`, `--sync` or `--sync true` turns it on |
| | `AMQHORAD_ACCESS_KEY`, `AMQHORAD_SECRET_KEY` | The keys of one account that may do everything. Only in the environment, so that the secret does not show in the list of processes. The access key is `user` unless given; without the secret key the server does not start, unless the configuration file has accounts or `anonymous = true`, or only artefacts are served. An access key without a secret key never starts. An empty one counts as not given |
| `--config FILE` | `AMQHORAD_CONFIG` | The configuration file (below). Without it, every setting has its default |

`--s3`, `--dav`, `--sql` and `--sync` take `true` or `false`, also written
`--s3=false`; alone they mean `true`. Their variables take `true` or
`false` too, and an option wins over its variable.

The server needs keys, accounts in the configuration file, or
`anonymous = true` in it; without any of them it does not start, so that
serving without keys is never an accident. Only a server that serves
nothing but artefacts, which never take keys, starts without them. A server
with S3 and WebDAV off, without `--sql` and `--sync`, and without buckets in
`[artefacts]` serves nothing, and does not start (exit status 2).

### The configuration file

The configuration file is TOML.
[amqhorad.example.toml](amqhorad.example.toml) lists every key with its
default and says what it does; copy it and keep what you change. Every key
is optional. An unknown key, or a value of the wrong type, stops the server
at start-up with an error that names the key and its line, so that a typo
never passes for a default. The server reads the file only at start-up and
only from `--config`: it never looks for one by itself, so the settings in
force are those on its command line.

**At the top**

| Key | Default | Meaning |
|---|---|---|
| `anonymous` | `false` | Serve without keys: anyone who reaches the address may read and write every bucket. Not together with keys or accounts |
| `[[accounts]]` | none | More accounts, each with its buckets and whether it may only read ("Accounts and encrypted buckets" below) |
| `[buckets.NAME]` | none | The password of an encrypted bucket (the same section) |

**`[containers]`**: how the server keeps the containers open.

| Key | Default | Meaning |
|---|---|---|
| `wal` | `true` | WAL mode while the server runs, so that readers and the one writer do not wait for each other; each container goes back to the rollback journal when the server stops (R6). With `false`, uploads next to SQL writes wait for seconds |
| `full_sync` | `true` on macOS, else `false` | Whether each commit waits until it is on the disk itself. A plain `fsync` on macOS stops at the drive's cache, so a power failure can lose commits the server confirmed; a full sync takes milliseconds instead. Other systems ignore it |
| `readers` | `4` | How many more connections each bucket opens for reads: a container has one connection behind one lock, so reads on it would wait for each other. They open in the background after the bucket opens |
| `allow_plain` | `false` | In a bucket without a password, whether a new version over sealed content is written plain, with a warning in the log, instead of refused with 403 ("Accounts and encrypted buckets" below). It lowers that file's protection from then on |

**`[sql]`**: the limits of SQL, each a whole number of at least 1; what
the client sees when it reaches one is under "Limits" in "SQL".

| Key | Default | Meaning |
|---|---|---|
| `idle_seconds` | `10` | How long a stream's open transaction may wait for the next request before it is rolled back; an HTTP stream ends then. A bucket may lower it |
| `transaction_seconds` | `60` | How long a transaction may hold the bucket's writer before it is rolled back |
| `tasks_per_bucket` | `8` | How many blocking SQL tasks a bucket runs at once |
| `cursors_per_account` | `64` | Open cursors per account, over WebSocket and HTTP together |
| `sockets_per_account` | `64` | WebSockets per account |
| `socket_idle_seconds` | `300` | How long a WebSocket may send nothing before it is closed |
| `streams_per_socket` | `16` | Streams per WebSocket |
| `cursors_per_socket` | `4` | Open cursors per WebSocket |

**`[sync]`**: the limits of sync ("Sync" below).

| Key | Default | Meaning |
|---|---|---|
| `wait_seconds` | `50` | The longest a request for the state waits for a change; `0` never waits |
| `max_pack_mb` | `1024` | The largest pack or container a client may send, in MiB, also after decompression; at least 1 |

**`[dav]`**: what WebDAV does with the files macOS writes for itself
("Finder's housekeeping files" in "WebDAV" below), and with the empty file
a client makes before its content ("Empty files before the content").

| Key | Default | Meaning |
|---|---|---|
| `macos_metadata` | `"discard"` | `"discard"`: `._NAME`, `.DS_Store` and the like are kept in memory for a short time and never reach a container. `"keep"`: they are stored like any file |
| `macos_metadata_seconds` | `300` | How long one stays in memory after it was last written, at least 1 |
| `placeholder_seconds` | `60` | How long after a PUT made a new file empty the same account's PUT of content moves that empty version to the version trash; `0` keeps every empty version |

**`[artefacts]`**: the buckets served as static pages ("Artefacts over
HTTP" below).

| Key | Default | Meaning |
|---|---|---|
| `buckets` | `[]` | The buckets served read-only and without keys at `/artefacts/BUCKET/`: names, patterns ending in `*` (`"ci-*"`), or `"*"` for all, as for an account's `buckets`. A name that is no valid bucket name, or a `*` other than at the end, stops the server at start-up. Empty, every path under `/artefacts/` is a 404 |

### Running it on a network

The server speaks plain HTTP only. Keys, passwords and content cross the
network, so serve anything beyond `127.0.0.1` behind a reverse proxy that
speaks HTTPS, holds the certificate and renews it by itself. Three things
matter:

- **Pass the `Host` header unchanged.** S3 clients sign it, and the server
  checks the signature against the `Host` it receives.
- **Stream request bodies, and do not cap their size or the time they take.**
  Uploads can be large, and a proxy that buffers them first doubles the disk
  use and the wait.
- **Keep the server on `127.0.0.1`**, so that only the proxy reaches it.

A request for the sync state may wait up to `wait_seconds` (50) before
the server answers ("Sync"), so the proxy must wait longer for an
answer: Caddy and Traefik have no such limit by default, nginx's
`proxy_read_timeout` is 60 s.

A proxy that puts another address in `Host` (`127.0.0.1:9000`, say) breaks
S3's signatures, but WebDAV and SQL still work if it passes the public host
on in `X-Forwarded-Host` or in the `host=` of `Forwarded` (RFC 7239). The
server takes the first value of either as its own address too when it
compares a browser's `Origin` ("Browsers and other websites" below);
without them, pages of the public site cannot write or open a WebSocket.

[`proxy/`](proxy) holds two configurations to start from, each with what to
change before use:

| Files | For |
|---|---|
| [`Caddyfile`](proxy/Caddyfile) | [Caddy](https://caddyserver.com) 2.6 or later, which does all three by default |
| [`traefik.yml`](proxy/traefik.yml) and [`traefik-amqhorad.yml`](proxy/traefik-amqhorad.yml) | [Traefik](https://traefik.io) v3: the entry points and the certificate, then the routes. Traefik ends any request whose body takes longer than 60 s unless told otherwise, which `traefik.yml` does |

Both send browsers `Strict-Transport-Security`, so that a Basic login never
goes out in plain text again after the first visit, and both let SQL
through only from the addresses of your app servers; remove that part to
allow it from everywhere. Tested with Caddy 2.11 and Traefik 3.8 against
the server: S3 signatures hold, SQL works over HTTP and WebSocket, a
request with a forged `X-Forwarded-Host` from another website is refused,
and SQL from an address not listed is refused.

With nginx:

```nginx
location / {
    proxy_pass http://127.0.0.1:9000;
    proxy_set_header Host $http_host;
    client_max_body_size 0;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_http_version 1.1;
    # SQL over WebSocket
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $http_connection;
}
```

What is at stake, and what to do about it:

- **Anyone who reaches the server directly can pass for the proxy.** The
  server believes the `X-Forwarded-Host` and `Forwarded` headers of every
  request, and the address limits of a proxy do not apply to what goes
  around it. Keep it on `127.0.0.1`. If the proxy runs in a container,
  run both on a network that only they share, and never publish the
  server's port.
- **The keys are the only lock.** A key that leaks opens every bucket its
  account may use, and the server neither slows down nor locks out repeated
  failed logins. Use long random secrets (`openssl rand -hex 32`) in files
  only the server's user may read (`secret_key_file`), give each app an
  account of its own limited to its buckets, and make it `read_only` where
  it only reads. Never use `anonymous = true` on an address others reach.
- **SQL reaches your app's tables.** Any account may run SQL on the
  buckets it may use, within the guard ("SQL" below). Let it through only
  from your app servers, as the examples do, or start without `--sql`.
- **Artefacts are pages under your host name.** Anyone who may write a
  bucket listed in `[artefacts]` publishes pages there that every visitor
  can open. The sandbox keeps them away from the server's logins ("Artefacts
  over HTTP" below), but a page can still look like yours to a visitor.
  List only buckets that people you trust write to.
- **The proxy sees everything in plain text.** HTTPS ends there, so run it
  on the same machine. Its access log, if you turn one on, keeps every
  URL, and the URL of a presigned S3 request carries its signature until it
  expires.
- **No time limit is a trade-off.** A proxy that waits for an upload as long
  as it takes also lets a client hold connections open. Where uploads have a
  known size, give the read a limit that still fits the slowest one.
- **A bucket's password sits with the server.** Encrypted buckets protect a
  container that leaves the server without the configuration file (a
  backup, a stolen disk); the server itself reads everything, and some
  names wait beside the container in plain text ("Accounts and encrypted
  buckets" below).

### Browsers and other websites

A browser sends a request to the server whenever a page tells it to, the
page of any website included, and it adds the Basic login it saved for
the server (for WebDAV, say). On a server without keys, no login is needed
at all. A form's POST and a simple `fetch` (a GET or POST of `text/plain`,
`application/x-www-form-urlencoded` or `multipart/form-data`) go out
without asking the server first, and S3 would take an upload from a form
(POST Object) and a list of keys to delete (DeleteObjects) in a POST of
`text/plain`. So a request to S3, WebDAV or sync with any method but GET, HEAD
and OPTIONS gets 403, and changes nothing, when it carries:

- `Sec-Fetch-Site: cross-site` or `same-site`, which browsers send for a
  page of another site or of a sibling host, or
- an `Origin` that is not the server's own: `http` or `https` with the host
  and port of `Host`, of the first value of `X-Forwarded-Host`, or of the
  `host=` of the first element of `Forwarded`. The `null` origin of a
  sandboxed page (the artefacts endpoint's) is never the server's own.

A page cannot set or change these headers. S3 and WebDAV clients (the AWS
SDKs and command line, rclone, Finder, Windows, cadaver) send neither, and
a page of the server's own origin sends its own, so neither is affected.
GET and HEAD stay open, so links and downloads work. Other methods, and
headers such as `Authorization`, need the server's consent first (a CORS
preflight), which no endpoint but the artefacts endpoint gives, and that one
only for reads. SQL has rules of its own ("SQL").

## Accounts and encrypted buckets

The keys in the environment are one account that may do everything. The
configuration file adds more, and gives buckets a password:

```toml
[[accounts]]
access_key = "app"
secret_key_file = "app.secret"   # or secret_key = "…"
buckets = ["docs", "team-*"]     # default: every bucket ("*")
author = "Jane Doe"              # default: any
may_purge = false                # default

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
| `read_only = true` | GET, HEAD and listings over S3; GET, HEAD, OPTIONS and PROPFIND over WebDAV; SQL that only reads (anything else fails as the guard's refusals do); GET and `fetch` over sync. No bucket creation |
| `author` | Over sync, add only versions with this author (1 to 1,024 bytes). S3, WebDAV and SQL do not look at it |
| `may_purge = true` | Over sync, delete for good. Without it an account can only move things to the trash there. S3, WebDAV and SQL do not look at it. The account from the environment always may, and so may anyone on a server without keys |
| Otherwise | Everything in its buckets, creating buckets that match its patterns included. CopyObject needs the right to use the source's bucket as well |

A Hrana stream belongs to the account that began it: another account's
request with its baton fails. Over WebSocket, a later `hello` renews the
token of the socket's account, as Hrana has it for a token that runs out;
one with another account's key gets a `hello_error` and the socket closes,
so that streams opened as one account never run as another.

A bucket with a password is encrypted (SPECIFICATION.md, section 2): the
server unlocks it when it opens it, and in the container seals the names
and the content of everything written from then on. Some of the names wait
beside the container in plain text (see below). A new bucket, or a plain container that is
given a password, gets it as its first key, labelled `amqhorad`. A container
with keys must be unlocked by the password; if it is not, the bucket's
requests fail and the log says why.

The server writes as the [command line](../cli/README.md) does: sealing is
sticky, so a new version over sealed content is sealed too
(SPECIFICATION.md 2.11).

- **A bucket with a password** writes as `amqhora cp --seal` with the key
  at hand: new names and every new version are sealed, also a new version
  of a file that was plain.
- **A bucket without a password on a container with keys** stays locked,
  and the server works as the command line without a key. What is plain it
  serves. Sealed content it cannot read: a GET of it (S3 and WebDAV), and
  a copy of it (CopyObject, UploadPartCopy, WebDAV COPY, and MOVE to
  another bucket), is refused with 403 (`AccessDenied` over S3) before the
  answer begins, within the bucket too. So is a copy of a folder with
  sealed content or a sealed name anywhere in it. Listings leave sealed names out, and a key in or below a
  folder with sealed names needs the key, since only the key can compare
  names: 403, for reads and writes. A new version of a file whose current
  version is sealed would have to be sealed, which the server cannot do,
  so it is refused as `cp` onto such a file without a key is: 403
  (`AccessDenied` over S3) for PUT, a multipart upload's completion,
  CopyObject onto the file and WebDAV PUT, and the file keeps its
  versions. A partial WebDAV PUT reads the sealed content first and is
  refused for that. A WebDAV COPY or MOVE with `Overwrite: T` writes no
  version: the file there goes to the trash, sealed as it is, and the copy
  takes its place, as a DELETE and a PUT would. With `allow_plain = true`
  under `[containers]` such a version is written plain instead, as `cp
  --allow-plain` writes it, and the log warns ("the version before is
  sealed, but the server has not the bucket's password: this version is
  not sealed").

What stays readable in an encrypted bucket's file:

- Sizes, times, the tree's shape, and media types (as the format leaves
  them).
- No MD5 is stored, since it would tell whether a guess of the content is
  right: the ETag is the keyed hash of the content instead, and so not the
  MD5 that some clients compare with the content they sent.
- Headers and user metadata would be stored in plain text, so a PUT, a
  multipart upload or a CopyObject with `MetadataDirective: REPLACE` that
  gives any (`x-amz-meta-*`, `Cache-Control`, …) fails with
  `NotImplemented`; the same write without them works. A copy into an
  encrypted bucket (CopyObject, WebDAV COPY and MOVE) drops the source's
  headers.
- WebDAV dead properties would be node properties in plain text, and a
  client may put anything in one, so an encrypted bucket keeps none:
  PROPPATCH refuses each property with 403, and PROPFIND shows none.
- Nothing of the content waits in plain text. Multipart parts in
  `<data>/.amqhorad/uploads/` are sealed in chunks of 64 KiB with
  XChaCha20-Poly1305, under a key derived from the bucket's password with
  Argon2id and a salt in `<data>/.amqhorad/keys/`, so that they survive a
  restart with the same password; a part's ETag is a keyed hash, not its
  MD5. The spool files of WebDAV uploads and of copies are sealed under a
  random key that only the server's memory holds.
- Names outside the container are plain: `<data>/.amqhorad/locks.json`
  holds the path of every WebDAV lock (bucket and key), and
  `<data>/.amqhorad/uploads/<id>/upload` holds the bucket, the key, the
  media type and the start time of each multipart upload until it is
  complete or aborted.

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
| Bucket `docs` | The file `docs.amqhora` in the data folder. A container already there is a bucket if its name in lower case is a valid bucket name: `Reports.amqhora` is the bucket `reports`, and keeps its file name. If several files differ only in case, the one in lower case is served (else the first in byte order), and the log warns about the others (with `RUST_LOG=warn`). `dav`, `sql`, `sync` and `artefacts` are reserved: a container of such a name is no bucket for any endpoint |
| Key `a/b/c.txt` | The file `c.txt` in the folders `a` and `b`. Each part of a key must be a name the format allows: no empty part, no `.` or `..`, no control characters, at most 255 bytes |
| Folders on the way | Made by the write and marked so (the node property `amqhorad.implicit`). An S3 delete that leaves one empty moves it to the trash, and so the empty ones above it, unless a WebDAV lock covers it or it is protected against deletion. One that stays empty otherwise (after a WebDAV DELETE or MOVE, which keep the folder they leave; under a lock) becomes an ordinary folder, which S3 lists as `a/b/` |
| Key `a/b/` with no content | The folder `a/b` itself, which stays when it is empty. ListObjects and ListObjectVersions list it, the latter with one version whose ID is `null` |
| PUT, CopyObject, CompleteMultipartUpload | A new version of the file |
| Versions kept | As many before the current one as the file's `keep_copies` says (SPECIFICATION.md, section 2). A file the server makes keeps every version. The server does not change the setting of a file made elsewhere: one made by a library keeps 3 by default, and one set to `0` keeps only its current version, so a write by S3 or WebDAV removes the one before. ListObjectVersions shows only the versions that are there; a version ID that went is `NoSuchVersion` |
| `Content-Type` | The version's media type: the one the request gives, else the current version's, else one guessed from the extension of the key's last part, else `application/octet-stream`. The guess is the [command line](../cli/README.md)'s, from the crate [media-types](../media-types/src/lib.rs) that both use: its own table first (`application/xml`, `application/yaml`, `application/toml`, `application/vnd.sqlite3` among them), then the larger one of `mime_guess`. `application/octet-stream` and `binary/octet-stream` (which S3 clients send when they know no type; the AWS SDK for Rust always does), and a type the format refuses, count as none given |
| `x-amz-meta-*`, `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires` | Kept with the version in the server's table `x_amqhorad_headers` and returned by GET and HEAD as given. User metadata is limited to 2 KiB (`MetadataTooLarge`). CopyObject copies them, or with `MetadataDirective: REPLACE` takes the request's; a multipart upload takes them when it begins. WebDAV writes none; its COPY and MOVE carry them |
| CopyObject | What the command line's `cp` carries within a container (the library's copy): the content and media type of the source's version, its flags, `keep_copies`, node properties (WebDAV dead properties included) and previews, with no history; and the version's ETag and headers. Onto an existing file, the content becomes a new version of it, which keeps its own properties and history, as `cp` onto a file does. Between buckets the server carries the same. The new version has the ETag of the version copied, within a bucket, between buckets and onto an existing file alike: also a multipart upload's ETag with `-N`, where S3 would give a single request's copy the MD5 of the content, because a copy within a bucket shares the content and does not read it. A copy into an encrypted bucket is sealed, has the keyed hash as its ETag, as everything there, and drops the headers; one of sealed content needs the source bucket's password (`AccessDenied`), and is plain in a bucket without one |
| ETag | The MD5 of the content, or for a multipart upload the MD5 of the parts' MD5s with `-N`; a copy keeps the ETag of the version it copies. The server keeps it in its own table `x_amqhorad_objects`. A version that another program wrote gets the first half of its SHA-256 instead |
| Version ID | The version's ID |
| DELETE | Moves the file to the trash. The answer is a delete marker whose version ID is the file's ID |
| DELETE with a version ID | Moves that version to the trash. If it was the current one, the one before becomes current; if it was the only one, the file goes to the trash |
| DELETE of a delete marker | Takes the file out of the trash. If its folder is in the trash too, the file goes into folders made again at its old key |
| DeleteBucket | Only if nothing is outside the trash. The container file goes with its trash and its `-wal` and `-shm` files, and so do the bucket's multipart uploads, its WebDAV locks and the salt of its multipart key |
| A key under a WebDAV lock | Every write to it is refused with `Locked` (423): PUT, DELETE, a copy onto it, CompleteMultipartUpload, its entry in DeleteObjects. S3 sends no lock token, so it cannot hold the lock; reads go on |

A GET of a whole object checks the content against its hash while it is
sent, and holds back the last byte until the check passes: damaged content
ends the response short of its length, so the client sees a failed
download, not wrong bytes. A range is not checked, as in the library.

Errors map onto each protocol's conventions:

| Case | S3 | WebDAV |
|---|---|---|
| Nothing there; a path through a file, when reading | `NoSuchKey`, `NoSuchBucket` (404) | 404 |
| A file where a folder must be, or a folder where a file must be, when writing | `ObjectConflict` (409) | 409 (PUT, MKCOL, the destination of COPY and MOVE) |
| A name the format refuses; a path deeper than it allows (255 folders) | `InvalidObjectName` (400) | 403 |
| A read-only or protected node; a sealed name or sealed content without the password | `AccessDenied` (403) | 403 |
| A WebDAV lock without its token | `Locked` (423) | 423 |
| Another request changed the node meanwhile (it went to the trash, or a version became the current one) | `OperationAborted` (409) | 409 (as a file where a folder must be) |
| A condition fails | `PreconditionFailed` (412); 304 for `If-None-Match` and `If-Modified-Since` on reads | 412; 304 on reads |
| Headers in an encrypted bucket | `NotImplemented` (501) | (WebDAV writes none) |
| A body shorter than its `Content-Length` | `IncompleteBody` (400) | as dav-server answers |
| The server's disk is full | `InsufficientStorage` (507) | 507 |
| Any other I/O error of the server | `InternalError` (500) | 500 |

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
network drive) and tools such as `rclone` and `cadaver` work. The files
macOS writes for itself (`._NAME`, `.DS_Store`) stay in memory for a short
time instead of in the container, unless the server keeps them
("Finder's housekeeping files" below).

| WebDAV | In the container |
|---|---|
| MKCOL `/dav/name` | Creates the bucket `name` |
| MKCOL in a bucket | Creates a folder; it stays when it is empty |
| GET | The content; a GET of a whole file checks it against its hash, as S3's GET does |
| PUT | A new file, or a new version of the file. The media type as for S3: the request's `Content-Type`, else the current version's, else from the name's extension. The folder must exist (409 otherwise). `If-Match` and `If-None-Match` hold for the write itself: dav-server checks them before the upload, and the write checks them again with the key held, so a write in between gets 412. An empty body writes an empty version, as S3's PutObject does; the empty version of a new file goes to the version trash when the same account's content follows soon ("Empty files before the content") |
| DELETE | Moves the file or folder to the trash, a folder as one item with all inside, as `amqhora rm -r` does: restoring the folder brings it back whole. A folder with something protected against deletion inside stays, all of it (403). The folder it was in stays, also one that an S3 write made on the way (which becomes an ordinary folder). A bucket cannot be deleted over WebDAV: 403, and nothing in it changes |
| MOVE in a bucket | Moves or renames the node; its history comes along. The folder it leaves stays, as after DELETE |
| MOVE to another bucket | A copy as COPY makes it, of a file or of a folder with all inside, then the source to the trash, where its history stays. A source protected against deletion, itself or anything inside, is refused (403) before the copy; if the source cannot go for another reason, the copy goes again and the MOVE fails |
| COPY | What S3's CopyObject carries (see the S3 table): content, media type, flags, `keep_copies`, node properties (dead properties included), previews, the S3 headers, within a bucket and between buckets. A folder is copied whole; with `Depth: 0`, only the folder and its properties (onto a folder that exists, only its dead properties, which replace the destination's). A folder copied to `/dav/name/` of a bucket that does not exist makes the bucket; no COPY replaces a bucket that exists |
| PROPPATCH | Optional: sets and removes dead properties, node properties of the file or folder ("Dead properties" below) |
| LOCK, UNLOCK | Optional: locks kept in `<data>/.amqhorad/locks.json` ("Locks" below) |

The operations above PROPPATCH are all a client needs to read and write
files. Locks and dead properties are extras for the clients that use
them: a client that never sends LOCK or PROPPATCH reads and writes as
well, and meets a lock only when another client holds one on what it
writes (423). Clients such as Finder and Windows Explorer lock a file
while they write it, and some editors keep their own metadata in dead
properties.

A MOVE or COPY onto an existing file or folder (`Overwrite: T`) moves the
destination to the trash first, as WebDAV has it, a folder as one item
with all inside, and its locks go with it; a lock on the destination
needs its token in the `If` header. So a COPY onto a file replaces it,
where S3's CopyObject adds a version. What would fail once the
destination is gone is refused (403) before it goes, so that a refused
COPY or MOVE changes nothing: a source inside the destination, a folder
moved into itself, content or a name the copy cannot read without the
source bucket's password, a MOVE to another bucket of something
protected against deletion, and a result more than 255 levels deep.
A COPY or MOVE from or onto `/dav/` itself, which lists the buckets and
is no folder, is refused (403).

Without the bucket's password, a GET of sealed content is refused with 403
(see "Accounts and encrypted buckets").

### Locks

A client that wants to keep others from writing a file while it works on
it takes a lock with LOCK and gives it back with UNLOCK. Locks are kept in
`<data>/.amqhorad/locks.json`, so that they survive a restart; one whose
timeout has run out no longer counts.

A lock covers its path, and with `Depth: infinity` everything below it;
PROPPATCH without its token answers 423 like any other write. S3 writes
respect it (see the S3 table), and sync refuses a pack that changes a node
a lock covers, or a folder with one below it (423 `LOCKED_BY_WEBDAV`); SQL
writes do not, since SQL sees rows, not paths.

Every lock, exclusive or shared, runs out after at most two hours, so
that a client that forgets its lock, or crashes, keeps others from writing
for a limited time only. A lock or refresh gets the timeout of its
`Timeout` header (the first one it names) up to that maximum; one asked for
without a timeout, with `Infinite` or with a longer one gets the maximum.
The server reads the header itself: dav-server would cut an exclusive
lock's timeout to 10 minutes. Locks kept from an earlier run
are cut to two hours when the server starts, and to a bucket's own
maximum when a request to the bucket comes, as are locks taken before the
bucket lowered it; each counts from when it was taken. A bucket may lower the maximum,
never raise it, with the container property `amqhorad.max_lock_seconds`
(a positive whole number of seconds), for example with the
[command line](../cli/README.md):

```sh
amqhora -f buckets/docs.amqhora prop --container amqhorad.max_lock_seconds 600
```

A value that is not a positive whole number, such as `0`, `-5` or
`10 min`, is ignored, and the two hours apply. The root `/dav/`, which
lists the buckets, cannot be locked (403), since its lock would cover every
bucket; nor can anything outside a bucket the account may use (404).

### Dead properties

A client that keeps metadata of its own on a file or folder can store it
on the server. The properties a client sets with PROPPATCH ("dead"
properties, which the server stores but does not interpret) are node
properties of the file or folder (SPECIFICATION.md, section 2.8), so
other programs read them, and they live and die with the node:

- **Key:** `amqhorad.dav.` and the property's name in Clark notation,
  `{namespace}name`: `<x:author xmlns:x="urn:example">` is
  `amqhorad.dav.{urn:example}author`, a property without a namespace
  `amqhorad.dav.{}name`. Like the server's other keys
  (`amqhorad.implicit`, `amqhorad.max_lock_seconds`), they start with
  `amqhorad.`. WebDAV sees only these: other node properties (`title`,
  `purpose`, …) are neither listed nor writable over WebDAV.
- **Value:** the property's content as XML text: `Ada &amp; Bob` for
  `<x:author>Ada &amp; Bob</x:author>`, and child elements with the
  namespace declarations they use, e.g. `<y:leaf xmlns:y="urn:y">1</y:leaf>`.
  Not kept: comments, attributes of the property element itself (such as
  `xml:lang`), and the namespace of an attribute (dav-server's parser
  drops it). A value that is not well-formed XML content,
  which another program may have written, reads as text.
- **Limits:** those of node properties, keys of at most 255 bytes and
  values of at most 64 KiB (of the value as stored, so a `>` counts 4
  bytes as `&gt;`). A property beyond them answers 507 (Insufficient
  Storage, as RFC 4918 has it for a property the server cannot record).
  dav-server reads at most 64 KiB of a PROPPATCH body.
- **All or nothing:** when one property of a PROPPATCH cannot be set or
  removed, nothing changes, and the others answer 424 (Failed Dependency).
  Set and remove apply in the order of the request. Removing a property
  that is not set succeeds.
- **Who may:** as for every write, an account with `read_only` gets 403,
  and a lock needs its token. An encrypted bucket refuses each property
  with 403 (see above). `DAV:displayname` and `DAV:getcontentlanguage` are
  dead properties too; other live properties (`getetag`, …) answer 403.
- **Copy, move, delete:** a MOVE keeps the node and so its properties,
  across buckets too (there a copy and a delete). A COPY gives each file
  and folder it makes the properties of its source, and a COPY onto a
  file replaces the file's properties with the source's. A copy into an
  encrypted bucket takes none of them. A new version
  (PUT) keeps them. A DELETE moves the node with its properties to the
  trash: a new file or folder at the same path starts without any.

### Empty files before the content

Finder and Windows Explorer copy a file to a WebDAV volume in two PUTs:
the first makes it empty, the second, milliseconds to seconds later,
sends the content. Kept as they come, every file copied this way would
begin with an empty version 1, and a revert to it would empty the file.
So when a WebDAV PUT makes a new file empty, the server notes it in
memory for that account; when the same account's next PUT of content to
it follows within `placeholder_seconds` (60) of `[dav]`, and the empty
version is still the file's only one (no comment or author, not signed),
the content is written as version 2 and the empty version 1 then goes to
the version trash. Nextcloud likewise keeps no version of an empty file.

Version labels stay as they are: `amqhora log` begins with 2, `log -a`
also shows 1, marked `(in trash)`. `amqhora trash restore PATH VERSION`
brings it back, and S3 then lists it again with its ETag; until then S3
lists only the versions outside the trash, as for any version there.
The empty version stays when the PUT of content comes later, from another
account, or after another version was written, by any protocol or
program; a file emptied on purpose, alone or after it had content, keeps
its empty version too. S3 is left alone: a PutObject sends the whole
object, an empty object written over S3 is meant (a marker, a flag), and
its client holds the version ID the response gave. A restart forgets the
notes; an empty version then stays. Should moving it to the trash fail,
the upload still succeeds and the log says why.

### Finder's housekeeping files

When Finder copies `a.pdf` to a WebDAV volume, macOS also writes
`._a.pdf`, an AppleDouble file with the file's extended attributes: Finder
tags, the quarantine flag, the address it was downloaded from
(`kMDItemWhereFroms`), and rarely a resource fork. A folder Finder shows
gets a `.DS_Store` with the window's view settings. Stored, these files
are clutter that S3, SQL, the command line and every other client see,
one per file, and the download addresses tell others where each file came
from. So by default the server discards them, as SabreDAV's
TemporaryFileFilterPlugin does; `macos_metadata = "keep"` in `[dav]`
stores them like any file, so that tags and the rest travel with the files
to other Macs.

With `discard`, a name is housekeeping when it starts with `._`, or is
`.DS_Store` (view settings), `.TemporaryItems` (where apps save before they
replace a file), `.Trashes`, `.fseventsd`, `.Spotlight-V100` (a volume's
trash, event log and search index), `.apdisk` (a volume's description) or
`Icon\r` (a folder's custom icon; the icon itself is in `._Icon\r`).
Names compare as bytes: `.ds_store` is an ordinary file. What WebDAV
writes at such a name, or anywhere below a folder of such a name, never
reaches the container:

- **Kept in memory** for each account, `macos_metadata_seconds` (5
  minutes) after it was last written, so that Finder reads back what it
  wrote: PUT, MKCOL, GET, PROPFIND, LOCK, UNLOCK, DELETE, COPY and MOVE
  work on it as on any file or folder, and the account's PROPFIND lists
  list it next to the container's files, as SabreDAV does. After the time
  it is gone (404). Nothing of it is ever on the disk, also in an
  encrypted bucket, and a restart forgets it.
- **Seen only by the account that wrote it** over WebDAV, and in that
  bucket: not by other accounts, nor S3, SQL or other programs. A server
  without keys has one account.
- **Bounded**: an account holds at most 1,000 such files and folders and
  16 MiB of content. Past either, the one written longest ago goes, so
  that Finder's copies never fail for them; a single file larger than
  16 MiB is refused with 507 (Insufficient Storage) as its upload passes
  the limit.
- **No dead properties** (PROPPATCH answers 403 for each). Locks on these
  names are kept with the other locks.
- **Between memory and the container**, a COPY or MOVE of a file crosses:
  a kept file copied or moved to an ordinary name is written to the
  container as a new file, as a PUT writes it (so an app that saves in
  `.TemporaryItems` and then moves the file into place works); a stored
  file copied or moved to a housekeeping name is read into memory, and a
  MOVE then moves the stored one to the trash, as a DELETE does. A folder
  crosses neither way (403), so that a COPY or MOVE never half-moves a
  tree.

A housekeeping name the container already holds at that place, stored
before with `keep` or by another program, is an ordinary file or folder:
listed to everyone, written as a new version, deleted to the trash. So is
everything below it. A file that S3 writes at a name an account keeps in
memory takes the name from then on. With `keep`, `Icon\r` is refused
(403), since the format allows no control characters in names.

To remove the `._*` and `.DS_Store` files a container holds, with the
[command line](../cli/README.md) and `jq`:

```sh
amqhora -f buckets/docs.amqhora --json tree / | jq -r 'def f($p): .children[]? | ($p + "/" + .name) as $q | if .type == "file" then select(.name | startswith("._") or . == ".DS_Store") | $q else f($q) end; f("")' | while IFS= read -r p; do amqhora -f buckets/docs.amqhora rm -- "$p"; done
```

They go to the trash, where `amqhora trash empty` deletes them for good.

On the Mac, `defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true`
stops `.DS_Store` on network volumes (after logging out and in again). No
setting stops the `._NAME` files: macOS writes them whenever a file has
extended attributes and the volume cannot store them itself, as a WebDAV
volume cannot.

### WebDAV conformance

[litmus](https://notroj.github.io/litmus/), the WebDAV test suite of the
neon library, runs against the server outside `make check`:

```sh
make amqhorad-litmus                         # litmus on PATH
LITMUS=/path/to/litmus make amqhorad-litmus  # or anywhere else
```

The target builds the server (debug), starts it on a free port of
`127.0.0.1` with a new temporary data folder and one account, makes the
bucket `litmus` with MKCOL, runs litmus's default groups (`basic`,
`copymove`, `props`, `locks`, `http`) against `/dav/litmus/`, and stops
the server. It writes what litmus prints to
[litmus/results.txt](litmus/results.txt), without the redrawn progress and
with the address replaced, so that a run with the same litmus gives the
same bytes. A failing test does not fail the target: `git diff
amqhorad/litmus/results.txt` shows what changed. litmus's trace of every
request is in `amqhorad/target/litmus/debug.log` (with `CARGO_TARGET_DIR`
set, in `litmus/` there).

Run it after a change to `dav.rs`, `locks.rs` or the dav-server version,
and commit the new `results.txt` with the change. The recorded file comes
from litmus 0.18; another version runs other tests, so compare like with
like.

To get litmus: Debian and Ubuntu have `apt install litmus` (0.13 in the
current stable releases); Homebrew has no formula. Otherwise build it from
the tarball on its page, which bundles neon: `./configure
--with-included-neon --without-ssl && make && make install`. It needs
expat or libxml2 (macOS has expat).

With litmus 0.18, all 106 tests pass and none is skipped. One warning
remains:

| Tests | What litmus sees | Why |
|---|---|---|
| `basic`: warning in `delete_fragment` | DELETE of `frag/#ment` deletes `frag/` | The HTTP layer (the `http` crate under hyper) drops a fragment from the request target before dav-server sees it, so the server cannot refuse it. HTTP clients must not send one (RFC 9112) |

MOVE, COPY (with and without `Overwrite`, of files and folders), dead
properties (PROPPATCH and PROPFIND, with namespaces, values in XML and
high Unicode), locks, PROPPATCH on locked resources, conditional PUTs with
`If` headers, and lock refreshes pass.

## SQL

With `--sql`, each bucket is also a database for the app's own tables, over
Hrana, the protocol of libSQL and Turso, in its JSON encoding: over HTTP
versions 2 and 3 (`/v2/pipeline`, `/v3/pipeline`, `/v3/cursor`), over
WebSocket versions 1 to 3 (the subprotocols `hrana1`, `hrana2` and
`hrana3`). So libSQL clients connect unchanged:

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

A browser that saved the Basic login for the server (for WebDAV, say) sends
it by itself with every request to the server, also with a form that a
page of another website submits there. That login must not let other
websites run SQL as the visitor, so:

- An HTTP request must have the content type `application/json` (any
  parameters, such as `charset`, allowed) or send the key as a bearer
  token; anything else gets status 415 and runs nothing. A page of another
  website can send neither without asking the server first (a CORS
  preflight), and the server grants no such request. libSQL clients send
  the bearer token, so they are not affected.
- A WebSocket upgrade with an `Origin` header that is not the server's own
  address gets status 403: the scheme `http` or `https` and the host and
  port of the request's `Host`, or of the public host a reverse proxy
  passes on (the first value of `X-Forwarded-Host`, or the `host=` of the
  first element of `Forwarded`; "Running it on a network" above). Browsers send the header
  with every upgrade; programs send none and are not affected. A page
  cannot put the proxy's headers on an upgrade, so trusting them lets no
  other website in. The socket itself logs in only with the token of its
  `hello`, which the saved login does not give, but on a server without
  accounts a socket needs no key at all, and a socket whose upgrade
  carries the login counts against the account's limit of sockets.

The rule for S3 and WebDAV ("Browsers and other websites") does not apply
to SQL over HTTP: a form that another website submits there already gets
415 for its content type.

| Hrana | Supported |
|---|---|
| `execute`, `batch` (with conditions), `sequence`, `describe` | Yes |
| `store_sql`, `close_sql`, `get_autocommit`, `close` | Yes |
| Streams (the baton): interactive transactions over several requests | Yes; a stream idle for 10 s ends and its transaction rolls back ("Limits" below) |
| Cursors (`/v3/cursor`; `open_cursor`, `fetch_cursor` over WebSocket) | Yes; rows are sent as they are read, so a large result never waits whole in memory. A client that reads nothing for 30 s ends its cursor |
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
later pipelines, a change to the schema, reads) runs alone. A statement that
rolls back SQLite's whole transaction (`INSERT OR ROLLBACK`, a conflict in
a column declared `ON CONFLICT ROLLBACK`) rolls back the group's: every
pipeline of the group then fails with status 500, and nothing of any of
them is written. Send such statements in a transaction left open, which
runs alone, to get their result as SQLite gives it.

The core tables belong to the library, so a guard (SQLite's authorizer)
stands between SQL and them:

- Writes go only to the app's tables, named `x_…` or `cache_…` (R12). The
  core tables can be read, apart from `encryption_keys`.
- The server's own tables, `x_amqhorad_objects` (ETags) and
  `x_amqhorad_headers` (S3 headers), and any other table named
  `x_amqhorad_…`, may be read, not written, dropped, altered or indexed:
  S3 answers with what they hold, and writes need them.
- No triggers, views, temporary objects, attached databases, extensions,
  or pragmas that change settings. Virtual tables only with `fts5`.
- A key with `read_only` runs only statements that write nothing. Its
  transactions are deferred (`BEGIN`, `SAVEPOINT`): `BEGIN IMMEDIATE` and
  `BEGIN EXCLUSIVE` would take the bucket's writer, and are refused. Its
  transactions never wait for the writer either.
- A table whose foreign key to a core table breaks R12 (not to its primary
  key, or without `ON DELETE CASCADE`) is refused and leaves nothing behind.
- New tables are registered in `extension_tables`, so `check` finds nothing
  wrong with them.

A file that S3 or WebDAV deletes and that the trash later purges takes the
rows that point at it with it, through the foreign key. The tables are not
encrypted, also in an encrypted container (SPECIFICATION 2.14).

All requests to a bucket share its one writer (SQLite's lock): an upload's
commit, a WebDAV save and an SQL write wait for each other. A transaction
held in a stream blocks the others until it ends, so the limits below end
it.

### Limits

Two things are scarce, and SQL must not take them from S3 and WebDAV. A
bucket has one writer: a transaction that writes holds it until it ends.
And SQLite's calls block, so each runs on a thread of the server's blocking
pool, which S3 and WebDAV use too; a cursor holds its thread while it runs.
So no client may hold either for long, and no client may open without end
what costs a connection or a thread.

| Limit | Default (key in `[sql]`) | What the client sees |
|---|---|---|
| A transaction waits for the next request | 10 s (`idle_seconds`) | It is rolled back. Over HTTP the stream ends: its baton gets status 400. Over WebSocket every request on the stream but `close_stream` fails with `TRANSACTION_TIMEOUT`, until the client closes it. An HTTP stream also ends after this time without a transaction |
| A transaction holds the writer | 60 s (`transaction_seconds`) | It is rolled back, whatever the client does; a statement still running is interrupted. The statement fails, and every request on the stream after it (`close` and `close_stream` aside) fails, with `TRANSACTION_TIMEOUT` |
| A WebSocket sends nothing | 5 min (`socket_idle_seconds`) | The server closes it (close code 1000) |
| Streams per WebSocket | 16 (`streams_per_socket`) | `open_stream` fails with `STREAM_LIMIT` |
| Open cursors per WebSocket | 4 (`cursors_per_socket`) | `open_cursor` fails with `CURSOR_LIMIT` until one is closed |
| WebSockets per account | 64 (`sockets_per_account`) | An upgrade that sends the key (`Authorization` header) gets status 429; else the `hello` gets a `hello_error` with `TOO_MANY_SOCKETS`, and the socket closes |
| Open cursors per account, WebSocket and HTTP | 64 (`cursors_per_account`) | `open_cursor` fails with `CURSOR_LIMIT`; `/v3/cursor` gets status 429 |
| A cursor's client reads nothing | 30 s (fixed) | The cursor ends: its entries end with an `error` entry, code `CURSOR_TIMEOUT` (a last line over HTTP, the last entry of `fetch_cursor` over WebSocket). If its transaction holds the writer, it ends at that deadline instead, with `TRANSACTION_TIMEOUT` |
| Blocking SQL tasks per bucket | 8 (`tasks_per_bucket`) | Nothing but a wait: a request waits until a task is free. A cursor counts until it ends |

A cursor is an open statement that a blocking thread steps through; it
cannot stop between rows without losing its place, so its thread waits
while the client reads, but at most 30 s for each wait. That bounds what a
client that stops reading takes; the limit on tasks per bucket bounds how
many threads SQL takes at all, so S3 and WebDAV always find threads.

A bucket may lower the idle time of its transactions, never raise it, with
the container property `amqhorad.sql_idle_seconds` (a positive whole number
of seconds), for example:

```sh
amqhora -f buckets/docs.amqhora prop --container amqhorad.sql_idle_seconds 3
```

As with `amqhorad.max_lock_seconds`, a value that is not a positive whole
number, or one above the server's, is ignored. The server reads it when a
stream begins; streams already open keep theirs.

## Sync

`/sync` keeps copies of a container on several computers in step with the
bucket. Each side sends only what the other lacks, and the format's `merge`
(SPECIFICATION.md, section 6) joins them. A copy is a full container: it
works offline, with IDs, versions, properties, authors and trash. It suits
apps whose users share documents and also work without a connection.

It is off unless `--sync` turns it on; off, everything under `/sync` is a
404. `sync` is a reserved bucket name either way, as `dav` and `sql` are.

- **State:** a list with a fingerprint of every node, and the IDs of the
  hard-deleted ones.
- **Pack:** a container file with only some nodes, sent in either direction.

| Request | Does | Right |
|---|---|---|
| `GET /sync/` | Lists the buckets the account may use | read |
| `GET /sync/BUCKET` | The whole container, for the first sync | read |
| `PUT /sync/BUCKET` | Makes a bucket from a whole container | write |
| `GET /sync/BUCKET/state` | The state; can wait for a change | read |
| `POST /sync/BUCKET/fetch` | A pack with the nodes asked for | read |
| `POST /sync/BUCKET` | Merges a pack into the container | write |

Keys are given as for WebDAV and SQL: Basic, or the secret key as a bearer
token. A bucket the account may not use is a 404. Packs, whole containers,
and JSON answers of more than 1 KiB to `GET` come compressed if
`Accept-Encoding` has `gzip`. A body may be sent with `Content-Encoding:
gzip`, and packs should be: an empty container has 156 KB, compressed 6 KB.
Another coding gets 415 `ENCODING`.

The server makes and receives packs in `<data>/.amqhorad/sync/`, one
folder per request, removed when the request ends; what a killed server
left there goes at the next start once it is a day old.

A client in Rust takes the fingerprints and packs from this crate:
`amqhorad::sync::Prints` (`Prints::of` a container, `etag`) and
`amqhorad::sync::build` with a `Want`. `tests/sync.rs` has a complete
client.

### Requests

**`GET /sync/`**

```json
{
  "protocol": 1,
  "time": 1798478901203,
  "author": "Jane Doe",
  "buckets": [
    {"name": "docs", "container_id": "0198…", "write": true, "purge": false, "encrypted": true}
  ]
}
```

- `protocol`: a client that does not know the number stops.
- `time`: the server's clock in Unix ms. The merge decides by the clocks of
  the computers, so a client whose own is more than a minute off should say
  so before anything is changed.
- `author`: what the account must write as author; `null` if it may write any.
- `purge`: whether the account may delete for good in that bucket; never
  where it may only read.

**`GET /sync/BUCKET`** answers with the container (`application/vnd.sqlite3`)
and the `ETag` of its state. The apps' own tables (`x_…`, `cache_…`) stay
behind, and with them the server's ETags and S3 headers, as does the node
property `amqhorad.implicit`; WebDAV dead properties and container
properties travel. Sealed content stays sealed: the client needs the
container's password.

A version that comes in over sync has no S3 headers, and its ETag is the
first half of its SHA-256, as for any version another program wrote.

**`PUT /sync/BUCKET`** takes a whole container, checks all its contents and
stores it without the apps' tables: 201 with the state's `ETag`. 409 `EXISTS`
if a bucket has that name or that container ID. An encrypted container needs
the bucket's password in the configuration first, else 422 `LOCKED`.

**`GET /sync/BUCKET/state`**

```json
{
  "container_id": "0198…",
  "container": "5b0e…",
  "nodes": {"0198…": "9f2c…"},
  "deleted": ["0198…"]
}
```

`container` is the fingerprint of what belongs to no node. The `ETag` names
the whole state, the same one after a restart.

| Given | Then |
|---|---|
| `If-None-Match: ETAG` | 304 if the state is still that one |
| with `?wait=SECONDS` as well | The server answers once the state changes, else 304 when the time is over (at most `wait_seconds`, and when the server stops) |
| `?since=ETAG` (with or without its quotes) | Only what changed after that state, with `"since"` in the answer |

The server remembers the last 4,096 states of a bucket while it runs. It
answers `since` with the whole state, without `"since"`, if it does not know
the one named. The whole state has about 35 bytes per node, compressed.

**`POST /sync/BUCKET/fetch`**

```json
{"nodes": ["0198…"], "deleted": ["0198…"], "contents": ["e3b0…"]}
```

`nodes` and `deleted` are what the client lacks or has with another
fingerprint, `contents` the hashes of the contents it has. The answer is a
pack. IDs that are gone meanwhile are left out.

**`POST /sync/BUCKET`** takes a pack, merges it in one transaction and answers
once that is committed:

```json
{"state": "\"8d1f…\"", "conflicts": [{"kind": "branch", "id": "0198…"}]}
```

`conflicts` is the merge's report. It may name again what the client's own
merge reported, since the merge does not know that the client has seen it.
Sending a pack twice changes nothing, so a client that got no answer sends it
again. A pack comes in whole or not at all.

### Packs

A pack is a valid container (rules R8–R10) with the original's container ID,
and:

- the root, the nodes sent, and all folders above them;
- for each of these nodes all its version rows, version tombstones,
  properties, signatures and previews;
- the tombstones of the hard-deleted nodes sent, with those of their versions;
- the container's properties, signatures and encryption keys, always;
- a `blobs` row for every version, and `blob_chunks` only for the contents
  the receiver lacks.

A node that is not in a pack is unchanged, never deleted: only a tombstone
deletes. The sender may guess which contents the server has. If the server
lacks one, it answers 409 `MISSING_CONTENT` with the hashes, and the client
sends the pack again with them.

### Fingerprints

The first 16 bytes, in hex, of the SHA-256 of a JSON array in the form of
RFC 8785 (integers as plain digits). BLOBs, IDs among them, are lower case
hex without dashes. A node's array has six entries:

| Entry | Holds | Order |
|---|---|---|
| The node | `[id, parent_id, type, name, role, head_version_id, keep_copies, is_writable, is_deletable, change_count, created_at, updated_at, changed_at, deleted_at]`; a sealed name is `{"mac": name_mac}` | |
| Versions | `[id, parent_id, version, blob_hash, deleted_at]` each | `id` |
| Version tombstones | `[id, version]` each | `id` |
| Properties, without `amqhorad.implicit` | `[key, value]` each; a value that is not text is `{"sql": …}` with what SQLite's `quote()` gives | `key` |
| Signatures of its versions | `id` each | `id` |
| Previews | `[max_px, media_type, encryption, length of data, created_at]` each | `max_px` |

The container's array has three, each ordered by its first column: its
properties (`[key, value]`), its signatures (`[id]` each, unlike a node's),
and its encryption keys (`[id, key_id, label]`).

Sealed bytes are never part of it: two copies may seal the same name or
content with other random values, and would send it to each other forever.

### One sync

```mermaid
sequenceDiagram
  participant C as Client
  participant S as Server
  C->>S: GET state (since, wait)
  S-->>C: what changed, or 304
  C->>S: POST fetch: what differs
  S-->>C: pack
  Note over C: merges it into its copy
  C->>S: POST pack: what still differs
  S-->>C: state, conflicts
```

A sync may stop anywhere and start again. Clients whose changes cross are in
step after the next round.

### What a client may send

| Rule | Otherwise |
|---|---|
| The account may write the bucket | 403 `READ_ONLY` |
| With `author` set for the account: every version the server lacks has that author | 403 `AUTHOR` |
| Without `may_purge`: no tombstone of a node the server has, none of a version of a file that keeps every version, and no lower `keep_copies` for such a file | 403 `PURGE` |
| No encryption key the server lacks | 403 `KEYS` |
| In a bucket with a password: names, contents, comments, authors and previews the server lacks are sealed | 403 `PLAIN` |
| No WebDAV lock covers what the pack changes | 423 `LOCKED_BY_WEBDAV` |
| The pack is a sound container of the same ID, and its contents match their hashes | 422 with the format's code (`CORRUPT`, `OTHER_CONTAINER`, `NOT_A_CONTAINER`, `WRONG_KEY`, …) |
| At most `max_pack_mb`, decompressed too | 413 `TOO_LARGE` |

A refusal is `{"code": "PURGE", "message": "…", "ids": ["0198…"]}`; `ids` are
the nodes, versions, keys or contents it is about. 503 `BUSY` means that
another write took too long: try again. Any request may also get 401
`UNAUTHORIZED` (wrong or missing keys), 404 `NO_SUCH_BUCKET`, 400
`BAD_REQUEST` or `INVALID_NAME`, 405 `METHOD`, or 413 `TOO_LARGE` (a body
of `fetch` over 64 MiB). A write from a page of another website gets a
plain 403 ("Browsers and other websites").

A refused change stays in the client's copy and is refused again next time.
So a client reads `write`, `purge` and `author` from `GET /sync/` and does not
offer what is not allowed. The way out is a new copy.

### Limits of sync

- **Rights are per bucket**, not per folder. Who may write a bucket may move,
  rename and trash everything in it.
- **The server reads everything.** An encrypted bucket needs its password in
  the configuration, else packs for it are refused with 422 `LOCKED`.
- **Clocks decide** which of two concurrent changes of a name or folder wins.
  Of a file's content both versions stay.
- **Removed properties come back** from a copy that still has them, as in
  every merge. Set them to an empty value instead.
- **Changed passwords need new copies**: a removed one comes back from other
  copies, a new one is refused.
- **A changed file is sent whole**, not only the changed part.
- **A merge reads the metadata of the whole container**, though not its
  contents: a pack with one changed file took 16 ms in a bucket of 2,000
  files and 155 ms in one of 20,000, each file with 1 KB (Linux, arm64).

## Artefacts over HTTP

A CI job builds documentation, a test report or a coverage report; people
want to open it in a browser, without keys and without an S3 client. The
artefacts endpoint serves the files of the buckets it lists as a static web
server would, read-only and without keys. It is off until a bucket is
listed:

```toml
[artefacts]
buckets = ["site", "ci-*"]   # names, or patterns ending in *
```

```text
http://127.0.0.1:9000/artefacts/site/                 index.html at the root of site.amqhora
http://127.0.0.1:9000/artefacts/site/docs/guide.html  the file docs/guide.html
```

The job publishes over S3 with keys that may write the bucket, and each
file that changed becomes a new version of it; with `--delete`, files gone
from the build go to the trash:

```sh
aws --endpoint-url http://127.0.0.1:9000 s3 sync ./dist s3://site/ --delete
```

A bad deploy is rolled back file by file with the
[command line](../cli/README.md): `amqhora -f buckets/site.amqhora log
index.html` shows the versions, `amqhora -f buckets/site.amqhora revert
index.html VERSION` makes one of them current again, and `amqhora trash
restore PATH` brings back a file that `--delete` removed. The endpoint serves the new
state with the next request.

| Request (GET or HEAD) | Answer |
|---|---|
| A file | Its current version's content, with the version's media type as `Content-Type` |
| A folder without its slash: `/artefacts/site/docs`, `/artefacts/site` | 301 to the same path with the slash, the query kept: `/artefacts/site/docs/?v=2` |
| A folder with its slash, the bucket's root included | The folder's `index.html`, if that is a file; otherwise 404. There are no listings |
| Nothing there; a node in the trash; a file without content; a bucket that is not listed or does not exist; `/artefacts/` itself | 404. In a listed bucket with a file `/404.html` at its root, that file's content, with status 404 (HEAD: its headers) |
| An encrypted bucket, whatever the path | 403 (below) |
| A path with an empty part (`a//b`), `.` or `..`, or an encoded `/` or NUL, also percent-encoded (`%2e%2e`) | 400, before anything is looked up |
| Any other method (PUT, POST, DELETE, OPTIONS, PROPFIND, …) | 405 with `Allow: GET, HEAD` |

Names are percent-decoded and compared as bytes, as in WebDAV: `caf%C3%A9`
is `café` written in NFC, and the same name in NFD is another name. A
bucket that is not listed answers exactly as one that does not exist, so
the endpoint does not tell which buckets there are; `artefacts`, like `dav`,
`sql` and `sync`, is no bucket name.

A site is served below `/artefacts/BUCKET/`, not at `/`: its links must be
relative (`docs/guide.html`, `../style.css`), or built for that base path,
as static site generators allow (a base URL or path prefix setting). A link
to `/style.css` reaches S3, not the bucket.

### What every answer carries

| Header | Value | Why |
|---|---|---|
| `Content-Security-Policy` | `sandbox allow-scripts allow-forms allow-popups allow-downloads` | On every answer of the endpoint, 404 page and redirects included. The page runs in an opaque origin (no `allow-same-origin`), so it is a stranger to this address: its `fetch` to S3, WebDAV or SQL goes without the WebDAV login the browser saved for the address, and their answers are closed to it. Without the sandbox, a page that anyone who may write a listed bucket published would share the origin of `/dav/` and could read and write every bucket of the visitor's login |
| `Access-Control-Allow-Origin` | `*` | An opaque origin is foreign to every address, its own included, so a page's `fetch` of its own files is a cross-origin request. No credentials are allowed, and the endpoint ignores any it gets |
| `X-Content-Type-Options` | `nosniff` | The browser takes the media type as stored, and does not guess another from the content |
| `Cache-Control` | `no-cache` | A cache may keep the file but asks again before each use. The paths of a site are not named after their content, so a longer lifetime would show a new deploy only after it ran out; the question costs one round trip, and the answer is a 304 without a body while the file is unchanged |
| `ETag` | The content hash in hex, a strong tag | `If-None-Match` with it answers 304. A new version with other content has a new tag |
| `Last-Modified` | When the version became the current one | `If-Modified-Since` answers 304 when `If-None-Match` is not given. A version that becomes current again (after a DELETE of the newest over S3) counts from then, not from when it was written |
| `Accept-Ranges`, `Content-Length` | `bytes`, the size | One byte range (`Range: bytes=0-99`, `bytes=500-`, `bytes=-100`) answers 206 with `Content-Range`; one beyond the end 416 with `Content-Range: bytes */SIZE`. Several ranges, or a broken header, answer the whole file with 200, as RFC 9110 allows. `If-Range` with another tag or time asks for the whole file |

The sandbox costs pages what needs their own origin: cookies,
`localStorage`, `sessionStorage`, IndexedDB and service workers do not
work, and neither does reading the content of a frame from the same
bucket. Scripts, forms, pop-ups, downloads and `fetch` of the page's own
files work. A page that needs more than that belongs on a web server of
its own, or behind the reverse proxy under a host name of its own.

Content is streamed in chunks, as S3's GET sends it: a whole file is
checked against its hash while it goes out, and damaged content ends the
answer short of its length.

### Who may read what

The endpoint asks for no keys and uses none, whether the server has keys,
accounts or `anonymous = true`: anyone who reaches the address reads the
listed buckets, and only them. A request's `Authorization` header changes
nothing. Nothing can be written through it.

Encrypted buckets are refused with 403 for every path: a bucket with a
password in the configuration, which the server unlocks for S3 and
WebDAV, and a container with any password or key, also for its plain
files, since a key in it says that someone meant to protect what is in
it. The endpoint never unlocks a container and never serves decrypted
content. A 403 rather than a 404, because it is the same for every path
and so tells nothing about the bucket's files, while it tells the one who
listed the bucket why nothing shows.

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
buckets, and that layer on the Rust library; sync and the artefacts endpoint
read the containers directly. The library's calls block;
the server is async (`tokio`), so content crosses between the two in
pieces through `streams.rs`.

```mermaid
flowchart TD
  s3["s3.rs (s3s)"] --> objects
  dav["dav.rs (dav-server)"] --> objects
  sql["sql.rs (Hrana, guard)"] --> store
  sync["sync.rs (copies elsewhere)"] --> store
  art["artefacts.rs (static pages)"] --> store
  art -. "content" .-> streams
  objects["objects.rs, versions.rs, listing.rs,<br/>conditions.rs, multipart.rs"] --> store["store.rs<br/>one open container per bucket"]
  store --> lib["impl/rust"]
  objects -. "content" .-> streams["streams.rs"] --> lib
```

| File | What it does |
|---|---|
| `main.rs` | Options and start-up of the binary |
| `lib.rs` | The configuration and the HTTP router, as a library, so that the tests start a server in their own process; the refusal of writes and WebSockets from other websites |
| `config.rs`, `access.rs` | The configuration file; accounts, and what each may do over S3, WebDAV, SQL and sync |
| `store.rs` | The data folder: one container file per bucket, opened once and kept open, with its read connections and its write queue |
| `objects.rs` | Objects independent of the protocol: a key is a path, an object a file, a write a new version; folders made and removed on the way |
| `copies.rs` | Copies of files and folders within a bucket and between buckets, for CopyObject, COPY and MOVE |
| `versions.rs` | Versions as S3 sees them, delete markers included |
| `listing.rs` | Listings in byte order, common prefixes, pages |
| `conditions.rs` | `If-Match` and its siblings (RFC 9110, section 13) |
| `multipart.rs` | Multipart uploads, kept in `<data>/.amqhorad/uploads/` |
| `sealed_spool.rs` | Temporary files of encrypted buckets, sealed in chunks |
| `locks.rs` | WebDAV locks, kept in `<data>/.amqhorad/locks.json`, and their maximum time; S3 writes check them |
| `s3.rs`, `dav.rs` | The S3 and WebDAV personalities: map each request onto the layer above |
| `artefacts.rs` | The artefacts endpoint: the files of the listed buckets as static pages, without keys, with the sandbox and the caching headers |
| `deadprops.rs` | WebDAV dead properties as node properties: keys, values in XML, copies |
| `finder.rs` | Finder's housekeeping files (`._NAME`, `.DS_Store`, …), kept in memory per account for a short time |
| `placeholders.rs` | The empty files WebDAV clients make before the content, noted in memory, whose empty version the next PUT moves to the version trash |
| `sql.rs`, `sql/ws.rs` | Hrana over HTTP and over WebSocket, streams with their own connections, cursors, the guard, the limits |
| `sync.rs`, `sync/state.rs`, `sync/pack.rs` | Sync over HTTP; fingerprints and what changed since; packs: building, checking, merging |
| `streams.rs` | Bridges between the library's blocking reads and writes and async bodies |

A change of behaviour that the format defines (what a write or a delete
does to the tree) belongs in the library, through the Lean model first
([CLAUDE.md](../CLAUDE.md)). The server decides only how S3, WebDAV and
Hrana map onto it.

## Tests

```sh
make amqhorad-test   # S3 through the AWS SDK for Rust, WebDAV, SQL, sync and the artefacts over HTTP, the binary
make amqhorad-lint   # cargo fmt --check and clippy
```

Each test starts a server on a free port with a temporary data folder.

`random_histories_converge` in `tests/sync.rs` changes three copies and the
bucket at random, syncs, and compares all four. After a change to sync or to
the library's merge, run more of them:

```sh
cd amqhorad && AMQHORAD_SYNC_SEED=1000 AMQHORAD_SYNC_RUNS=60 cargo test --test sync random
```

`make amqhorad-litmus` runs the WebDAV test suite litmus and records its
result ("WebDAV conformance" above); like the load test, it is not part
of `make check`.

`bench/` holds a load test against sqld (the Turso server) and MinIO, with
the last results: [bench/README.md](bench/README.md). It is not part of
`make check`.
