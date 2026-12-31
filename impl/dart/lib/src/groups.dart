part of 'container.dart';

// The parts of the API beyond the everyday work on the tree, content and
// versions. Each group is a view on its container and holds no state of its
// own; the container keeps the implementations.

/// The trash of a container ([AmqhoraContainer.trash]): soft-deleted nodes
/// and versions, which can be restored until they are purged.
final class AmqhoraTrash {
  const AmqhoraTrash._(this._c);

  final AmqhoraContainer _c;

  /// Moves a node to the trash. Everything inside it goes with it. Throws
  /// `IN_TRASH` only if the node itself is soft-deleted already.
  void delete(NodeId id) => _c._softDelete(id);

  /// Undoes a soft delete, under [newName] if given. Throws `NOT_IN_TRASH`
  /// unless the node itself is soft-deleted.
  void restore(NodeId id, {String? newName}) => _c._restore(id, newName: newName);

  /// Deletes a node, everything inside it and all their versions for good.
  /// Their IDs are kept as tombstones and can never be used again.
  void purge(NodeId id) => _c._purge(id);

  /// Deletes for good everything in the trash that can be: every soft-deleted
  /// node with everything inside it (unless something inside was made
  /// non-deletable), then every soft-deleted version of a writable file
  /// outside the trash. Their IDs are kept as tombstones. Content stays until
  /// [AmqhoraMaintenance.collectGarbage].
  void empty() => _c._emptyTrash();

  /// Whether a node is in the trash: soft-deleted itself, or inside a
  /// soft-deleted folder. Throws `NOT_FOUND` for an unknown ID.
  bool contains(NodeId id) => _c._trashContains(id);

  /// Moves one version of [file] to the trash. Throws `IN_TRASH` if it is
  /// there already or the file is in the trash, `NOT_WRITABLE` for a
  /// read-only file and `IS_HEAD` for the current version.
  void deleteVersion(NodeId file, VersionId version) => _c._softDeleteVersion(file, version);

  /// Takes one version of [file] out of the trash. Throws `NOT_IN_TRASH`
  /// unless it is soft-deleted.
  void restoreVersion(NodeId file, VersionId version) => _c._restoreVersion(file, version);
}

/// The app's own metadata of a container ([AmqhoraContainer.properties]):
/// text values by key.
final class AmqhoraProperties {
  const AmqhoraProperties._(this._c);

  final AmqhoraContainer _c;

  /// The value of one app property, or `null`.
  String? get(String key) => _c._property(key);

  /// Every app property, sorted by key. Changes to the map do not change the
  /// container; use [set].
  Map<String, String> get all => _c._properties;

  /// Sets an app property. Keys have 1 to 255 UTF-8 bytes, values at most
  /// 64 KiB; otherwise this throws `INVALID_PROPERTY`.
  void set(String key, String value) => _c._setProperty(key, value);

  /// Removes an app property; nothing happens if it does not exist.
  void remove(String key) => _c._removeProperty(key);
}

/// Free key-value metadata of single folders and files
/// ([AmqhoraContainer.nodeProperties]), and of the root, though metadata of
/// the whole container belongs in [AmqhoraProperties]. Use the recommended
/// keys ([propertyTitle], [propertyPurpose], …) for their meanings.
///
/// Keys have 1 to 255 UTF-8 bytes, values at most 64 KiB. Values are plain
/// text, never encrypted: keep no secrets there. Setting or removing a
/// property changes no node: no timestamp and no change count moves. It is
/// allowed on nodes in the trash and on read-only files (`is_writable`
/// freezes content, not metadata). Purging a node removes its properties;
/// copying it copies them.
final class AmqhoraNodeProperties {
  const AmqhoraNodeProperties._(this._c);

  final AmqhoraContainer _c;

  /// The value of one property of [node], or `null`. A stored value that is
  /// not text (written by another program, or a sealed value of a newer
  /// library) reads as not set. Throws `NOT_FOUND` for an unknown node.
  String? get(NodeId node, String key) => _c._nodeProperty(node, key);

  /// The text properties of [node], sorted by key; values that are not text
  /// are left out (see [get]). Throws `NOT_FOUND` for an unknown node.
  Map<String, String> all(NodeId node) => _c._nodeProperties(node);

  /// Sets a property of [node]. Checks, in order: `NOT_FOUND` (the node),
  /// then `INVALID_PROPERTY` for a key outside 1 to 255 bytes, then for a
  /// value over 64 KiB. Setting the stored value changes nothing.
  void set(NodeId node, String key, String value) => _c._setNodeProperty(node, key, value);

  /// Removes a property of [node]; nothing happens if it is not set. Throws
  /// `NOT_FOUND` for an unknown node.
  void remove(NodeId node, String key) => _c._removeNodeProperty(node, key);
}

/// The register of the tables apps add to a container
/// ([AmqhoraContainer.extensions], rule R12): `x_<vendor>_<name>` for their
/// own data, `cache_<name>` for derived data that anyone may drop.
/// Registering is recommended, not required, and does not need the table to
/// exist yet.
final class AmqhoraExtensions {
  const AmqhoraExtensions._(this._c);

  final AmqhoraContainer _c;

  /// Records what a table is for, replacing an earlier entry. Checks, in
  /// order: `INVALID_TABLE` for an invalid name ([isValidExtensionName]), then
  /// `INVALID_PROPERTY` for a [purpose] outside 1 byte to 64 KiB, then for an
  /// [owner] over 1 KiB. An empty owner is no owner. The entry's time comes
  /// from the clock; registering the same purpose and owner again changes
  /// nothing.
  void register(String name, {required String purpose, String? owner}) => _c._registerExtension(name, purpose, owner);

  /// The register's entry for a table, or `null`.
  AmqhoraExtension? get(String name) => _c._extensions('WHERE name = ?', [name]).firstOrNull;

  /// Every entry of the register, sorted by name.
  List<AmqhoraExtension> get all => _c._extensions('ORDER BY name');

  /// Removes a table's entry; nothing happens if there is none. The table
  /// itself stays: dropping it is the app's business.
  void remove(String name) => _c._removeExtension(name);
}

/// Full-text search over names, the node properties `title`, `description`,
/// `purpose` and `tags`, and the content of text files
/// ([AmqhoraContainer.search]; README, "The search index").
///
/// The index is the derived table `cache_search`, an FTS5 table any tool can
/// query. The library keeps nothing up to date while writing: a search first
/// brings the index up to date. Sealed names and content, and nodes in the
/// trash, are never indexed. The index is plain text in the file: share a
/// container with [AmqhoraMaintenance.cleanCopy], which leaves it out. On a
/// connection that refuses writes (`PRAGMA query_only`, as [openContainer]
/// sets with `readOnly`) the index is in a temporary database of its own
/// instead, and the file's is never read.
final class AmqhoraSearch {
  const AmqhoraSearch._(this._c);

  final AmqhoraContainer _c;

  /// The nodes that match [query], FTS5's `MATCH` syntax (terms, "phrases",
  /// `AND`, `OR`, `NOT`, `prefix*`, column filters), best first (FTS5's
  /// rank, then node ID), at most [limit] (1 to [maxSearchLimit]) of them.
  /// First brings the index up to date. Throws `INVALID_QUERY` for an empty
  /// query (or only spaces), one over 4,096 bytes, a limit out of range, or
  /// a query FTS5 refuses.
  List<AmqhoraSearchHit> query(String query, {int limit = defaultSearchLimit}) => _c._search(query, limit);

  /// Brings the index up to date, creating it if needed. [query] does this
  /// by itself; [refresh] lets an app do it at a time of its choosing.
  void refresh() => _c._refreshSearch();

  /// Removes the index from the file; the next search builds it again. On a
  /// connection that refuses writes it fails as every write does.
  void drop() => _c._dropSearch();
}

/// Preview images of nodes and of the container itself
/// ([AmqhoraContainer.previews]). The container's preview is the root's.
final class AmqhoraPreviews {
  const AmqhoraPreviews._(this._c);

  final AmqhoraContainer _c;

  /// Stores an image of [node] whose longest side is [maxPx] pixels (16 to
  /// 4,096), replacing the one of that size. The image must be PNG, JPEG or
  /// WebP; otherwise, or for another size, this throws `INVALID_PREVIEW`. The
  /// app decides what gets a preview and renders it; this library never
  /// decodes images. Previews are not part of the trash or of a file's
  /// versions: a node in the trash or a read-only file can get them too.
  void set(NodeId node, Uint8List image, {required int maxPx}) => _c._setPreview(node, image, maxPx: maxPx);

  /// The preview of [node] to show at [minPx] pixels: the smallest one at
  /// least that large, else the largest there is; `null` if it has none.
  AmqhoraPreview? get(NodeId node, {int minPx = 0}) => _c._preview(node, minPx: minPx);

  /// The previews of [node], smallest first. Sealed previews need the
  /// container unlocked (`LOCKED`).
  List<AmqhoraPreview> all(NodeId node) => _c._previews(node);

  /// Removes every preview of [node].
  void remove(NodeId node) => _c._removePreviews(node);

  /// [set] for the container: the root's preview.
  void setContainer(Uint8List image, {required int maxPx}) => _c._setContainerPreview(image, maxPx: maxPx);

  /// [get] for the container: the root's preview.
  AmqhoraPreview? container({int minPx = 0}) => _c._containerPreview(minPx: minPx);

  /// Makes [node]'s previews the container's: the root's previews become
  /// copies of them (none, if the node has none). Throws `IS_ROOT` for the
  /// root.
  void useAsContainer(NodeId node) => _c._useAsContainerPreview(node);
}

/// Field encryption of a container ([AmqhoraContainer.encryption]): the
/// passwords and keys that unlock it, and sealing what is stored.
final class AmqhoraEncryption {
  const AmqhoraEncryption._(this._c);

  final AmqhoraContainer _c;

  /// Adds a password that unlocks the container and returns the ID of its
  /// wrapping. The first password or key creates the data key and unlocks the
  /// container; every later one needs it unlocked (`LOCKED`). A password has 1
  /// to 1,024 bytes (`INVALID_KEY`); [label], at most 1 KiB, says what it is.
  ///
  /// The first password or key must be added outside a transaction of the
  /// caller ([StateError]): the container would keep a data key that a
  /// rollback removes from the file.
  NodeId addPassword(String password, {String? label}) => _c._addPassword(password, label: label);

  /// [addPassword] for a 256-bit key from the app, e.g. one kept in the
  /// system's keychain.
  NodeId addKey(Uint8List key, {String? label}) => _c._addKeyBytes(key, label: label);

  /// Removes a password or key: `NOT_FOUND`, `LOCKED` without the data key,
  /// `LAST_KEY` for the last one.
  void removeKey(NodeId id) => _c._removeKey(id);

  /// The passwords and keys that unlock the container, by ID.
  List<AmqhoraKeyInfo> get keys => _c._keys();

  /// Unlocks the container with a password: `NOT_ENCRYPTED` if it has none,
  /// `WRONG_KEY` if the password unlocks nothing.
  ///
  /// Argon2id runs with no lock held, and the key is taken only if the
  /// password or key it opened is still stored as it was. Another connection
  /// may replace it meanwhile; after two such tries the third runs in a read
  /// transaction, so unlocking can hold the lock for one derivation when keys
  /// change concurrently.
  void unlock(String password) => _c._unlockWithPassword(password);

  /// Unlocks the container with a key added by [addKey], as [unlock] does.
  void unlockWithKey(Uint8List key) => _c._unlockWithKey(key);

  /// Forgets the data key. Sealed names, comments and authors read as empty
  /// (`null`) until the next [unlock]; reading sealed content throws `LOCKED`.
  void lock() => _c._lock();

  /// Whether this connection holds the data key. Opening leaves a container
  /// locked. A key that another connection has replaced is forgotten first;
  /// if the file cannot be read for that check, the answer is the key held.
  /// The check reads the file, so while another connection writes it may
  /// wait up to the busy timeout (5 seconds) before it answers.
  bool get isUnlocked => _c._isUnlocked;

  /// Seals what is plain in [node] and everything below it, also in the
  /// trash: names (never the root's), the content, comment and author of
  /// every version, and previews. Sealing the root seals the whole container.
  /// Needs the container unlocked (`NOT_ENCRYPTED`, `LOCKED`); a signed
  /// version cannot be sealed (`SIGNED`). Plain content no version needs any
  /// more is deleted at once; `secure_delete` overwrites it, and
  /// [AmqhoraMaintenance.compact] gives the space back.
  void seal(NodeId node) => _c._sealNode(node);

  /// Replaces the data key with a new one, wrapped only with [password]:
  /// every other password and key is removed, since it wraps the old data
  /// key. Everything sealed is sealed again, also the values of [sealValue]
  /// in the tables of any app, so whoever had the old data key
  /// cannot read what is sealed from now on. Returns the ID of the new
  /// wrapping. Needs the container unlocked; a signed sealed version cannot
  /// be sealed again (`SIGNED`).
  ///
  /// Runs only outside a transaction of the caller ([StateError]): the
  /// container switches to the new key when the change is committed, and
  /// could not switch back if the caller rolled it back.
  NodeId rekeyWithPassword(String password, {String? label}) => _c._rekeyWithPassword(password, label: label);

  /// [rekeyWithPassword] with a 256-bit key from the app.
  NodeId rekeyWithKey(Uint8List key, {String? label}) => _c._rekeyWithKey(key, label: label);

  /// Seals [plain] for one place in the app's own table and returns what to
  /// store there. Neither the password nor the data key leaves the library.
  /// The value opens only for the same [table], [column] and [row] (the row's
  /// primary key, in the key's order: [int], [String] or [Uint8List]), so
  /// nobody can move it to another row unnoticed; after changing a key or
  /// renaming a table or column, seal the value again.
  ///
  /// The table must exist, be `STRICT` and have a primary key of `INTEGER`,
  /// `TEXT` or `BLOB` columns; the column must be `BLOB` or `ANY` and outside
  /// the key ([ArgumentError]). Then a rekey, by any program, finds the value
  /// and seals it again. Store it as it is: a rekey does not find one inside
  /// other data, such as JSON.
  ///
  /// Seal and store inside one write transaction of the app's connection
  /// (`BEGIN IMMEDIATE`). Otherwise a rekey may come between the two, and
  /// nothing opens the value any more.
  ///
  /// `INVALID_TABLE` for a name that is no extension table's, then
  /// `NOT_ENCRYPTED` or `LOCKED`.
  Uint8List sealValue(String table, String column, List<Object> row, Uint8List plain) =>
      _c._sealValue(table, column, row, plain);

  /// Opens a value that [sealValue] sealed for this place: `INVALID_TABLE`,
  /// `NOT_ENCRYPTED`, `LOCKED`, and `CORRUPT` if it is damaged, from another
  /// place or sealed with another data key.
  Uint8List openValue(String table, String column, List<Object> row, Uint8List sealed) =>
      _c._openValue(table, column, row, sealed);
}

/// Signatures of versions and of the whole container
/// ([AmqhoraContainer.signatures]).
final class AmqhoraSignatures {
  const AmqhoraSignatures._(this._c);

  final AmqhoraContainer _c;

  /// Signs one version of a file and returns the signature's ID. [signer] is
  /// a display name, at most 1 KiB; empty means none. A version in the trash
  /// cannot be signed. A signed version is never pruned.
  SignatureId signVersion(NodeId file, VersionId version, AmqhoraSigningKey key, {String? signer}) =>
      _c._signVersion(file, version, key, signer: signer);

  /// Signs the whole container as it is now: every file outside the trash
  /// that has content, with its current version. Later changes do not make
  /// the signature wrong; [verify] reports them as [SignatureStatus.changed].
  SignatureId signContainer(AmqhoraSigningKey key, {String? signer}) => _c._signContainer(key, signer: signer);

  /// Checks a signature and compares what it covers with the container as it
  /// is now. Whether the key is trusted is the app's decision. A signature of
  /// another scheme (`cms` is reserved) is `UNSUPPORTED_VERSION`.
  SignatureStatus verify(SignatureId id) => _c._verifySignature(id);

  /// Every signature, oldest first.
  List<AmqhoraSignature> get all => _c._signatureList();

  /// The signatures of one version, oldest first.
  List<AmqhoraSignature> ofVersion(VersionId version) => _c._versionSignatures(version);
}

/// Checking, repairing and compacting the file ([AmqhoraContainer.maintenance]):
/// its physical state, which the specification's operations always keep
/// valid, but which a crash of the storage, a bug elsewhere or a hand edit
/// can break. Also clean copies for sharing.
final class AmqhoraMaintenance {
  const AmqhoraMaintenance._(this._c);

  final AmqhoraContainer _c;

  /// Looks for damage and returns what it finds; empty means healthy. With
  /// [content], every blob's chunks are read and its hash checked, which
  /// reads the whole file; without it (the default, as in the Rust and
  /// Kotlin libraries) only their sizes are. Sealed content is checked only
  /// while the container is unlocked; locked, only its chunk sizes are.
  List<AmqhoraProblem> check({bool content = false}) => _c._check(content: content);

  /// Fixes what can be fixed without losing anything a user made: creates
  /// missing optimisation indexes, rebuilds the indexes, removes content no
  /// version uses and rows that belong to nothing (chunks, properties,
  /// previews and signatures whose owner is gone). Returns what [check]
  /// still finds afterwards: damaged content and broken nodes or versions
  /// need a backup. [content] is that of [check].
  List<AmqhoraProblem> repair({bool content = false}) => _c._repair(content: content);

  /// Gives the space of deleted data back to the file system (incremental
  /// vacuum) and returns how many bytes the file shrank by. Deleted data is
  /// overwritten as it is deleted (`secure_delete`), so this is about size,
  /// not privacy. Changes nothing a reader sees.
  int compact() => _c._compact();

  /// Writes a copy of the container to [path] without what should not travel
  /// with a shared file (README R11): the trash, soft-deleted versions,
  /// tombstones, unused content, container signatures, every derived
  /// `cache_` table such as the search index and, unless [history], every
  /// version but the current one of each file. The copy gets a new
  /// container ID: it was never shared, so it has nothing to merge with.
  /// Deleted content is overwritten and the copy is vacuumed, so its free
  /// pages hold nothing. Sealed values stay sealed with the same keys.
  ///
  /// Throws a [FileSystemException] if [path] exists and a [StateError] if a
  /// transaction is open; neither takes an ID from the ID source. The copy is
  /// built under a temporary name next to [path], which holds an empty file
  /// meanwhile, and renamed into place at the end. On failure nothing is left
  /// behind.
  void cleanCopy(String path, {bool history = false}) => _c._exportCleanCopy(path, history: history);

  /// Deletes the content no version uses any more, also no version in the
  /// trash.
  void collectGarbage() => _c._gcBlobs();
}

/// Exporting to and importing from the file system and other archive
/// formats ([AmqhoraContainer.exchange]).
final class AmqhoraExchange {
  const AmqhoraExchange._(this._c);

  final AmqhoraContainer _c;

  /// Writes the current content of everything in [from] (the root by
  /// default) to [path]: a folder with files and subfolders, a ZIP file or an
  /// SQLite Archive. A file without content becomes an empty file; times are
  /// those of the current versions. Sealed names and content need the key
  /// (`LOCKED`). Returns the number of files written.
  ///
  /// [from] and what is exported must not be in the trash: `IN_TRASH` if
  /// [from] is, and what is inside a folder in the trash is left out.
  ///
  /// Throws a [FileSystemException] if [path] exists. For a folder it
  /// throws an [UnportableNameException], before anything is written, if a
  /// name is not a portable file name (one of `\ : * ? " < > |`, a dot or
  /// space at the end, a name Windows reserves such as `CON` or `nul.txt`) or
  /// two names in one folder differ only in case. A ZIP file that would need
  /// ZIP64 throws a [TooLargeForZipException], also before anything is
  /// written. The folder is filled under a temporary name next to
  /// [path] and renamed at the end; ZIP and SQLite Archive files are created
  /// only if [path] does not exist. On failure nothing is left at [path], and
  /// nothing that was there before is touched.
  int exportTo(String path, {required AmqhoraArchive format, NodeId? from}) =>
      _c._exportTo(path, format: format, from: from);

  /// Imports a folder of the file system, a ZIP file or an SQLite Archive
  /// into the folder [into] (the root by default), in one transaction: all
  /// of it or nothing. Folders that exist already are reused; a file whose
  /// name is taken fails with `NAME_TAKEN` (unless [updateExisting]), a name
  /// that breaks the rules (2.2) with `INVALID_NAME`. Every file entry
  /// writes one version with its content, the media type [mediaTypeOf]
  /// gives for its path (by default `application/octet-stream`), [comment]
  /// and [author], as [AmqhoraContainer.write] takes them. [mediaTypeOf]
  /// runs for every file before the import starts, so it sees the container
  /// as it was before and may use it. Symbolic links are skipped, and in a
  /// folder everything else that is neither a regular file nor a folder
  /// (FIFOs, sockets, devices). Returns the number of files created or
  /// updated.
  ///
  /// With [updateExisting], a file entry whose name a file in its folder
  /// holds (not one in the trash) gives that file a new version, exactly as
  /// [AmqhoraContainer.write] would, with its checks (`NOT_WRITABLE`,
  /// `LOCKED` for sealed content without the key, …) and its pruning; a
  /// file entry where a folder is, and a folder entry where a file is, still
  /// fail with `NAME_TAKEN`. A failure at any entry undoes the updates
  /// before it too, with the versions their pruning removed.
  ///
  /// With [sealed], the names of the folders and files the import makes and
  /// the content of every version it writes are sealed. Without it,
  /// [sealing] chooses for the versions alone, as for
  /// [AmqhoraContainer.write]: like the file's current version (a new file
  /// has none, so plain), [Sealing.sealed] (plain names, sealed content) or
  /// [Sealing.plain] (also over sealed content, without the key). An updated
  /// file keeps its stored name.
  ///
  /// On a connection that refuses writes (`PRAGMA query_only`, as
  /// [openContainer] sets with `readOnly`) the `SqliteException` comes
  /// first, before the archive or folder is read. Then the archive is
  /// opened and its directory read, then [into] is checked, then the
  /// structure of the whole archive, then each entry in archive order (a
  /// folder's entries by the bytes of their names): the checks of
  /// [AmqhoraContainer.createFolder] or [AmqhoraContainer.createFile], then
  /// for a file its content and the checks of [AmqhoraContainer.write]. With
  /// [updateExisting], a file entry first runs the checks of
  /// [AmqhoraContainer.createFile] up to its name check (name, folder,
  /// trash, key), then, if a file holds the name, its content and the checks
  /// of [AmqhoraContainer.write] on that file. A name that is not UTF-8 is
  /// `INVALID_NAME` at its entry; [mediaTypeOf] sees such a name with a lone
  /// surrogate.
  ///
  /// Archives are untrusted: content is read, inflated and stored one piece
  /// at a time, so a large entry never has to fit in memory. A damaged
  /// archive, an entry that inflates to more or less than it declares, and an
  /// SQLite Archive whose `sqlar` is not a table or holds values of the wrong
  /// type throw a [DamagedArchiveException], as does a file of a folder that
  /// changes or is replaced while it is imported, and a file that is not an
  /// SQLite database. A ZIP file or an SQLite Archive that cannot be read
  /// (missing, without permission, a folder) throws the
  /// [FileSystemException] of opening it; a folder [path] that is missing
  /// or a file throws that of listing it (a [PathNotFoundException], or a
  /// [FileSystemException] whose OS error is `ENOTDIR`).
  int importFrom(
    String path, {
    required AmqhoraArchive format,
    NodeId? into,
    bool sealed = false,
    bool updateExisting = false,
    Sealing sealing = Sealing.likeCurrent,
    String? comment,
    String? author,
    String Function(String path)? mediaTypeOf,
  }) => _c._importFrom(
    path,
    format: format,
    into: into,
    sealed: sealed,
    updateExisting: updateExisting,
    sealing: sealing,
    comment: comment,
    author: author,
    mediaTypeOf: mediaTypeOf,
  );
}
