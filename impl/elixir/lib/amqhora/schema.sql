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
