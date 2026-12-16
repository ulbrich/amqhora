/// [AmqhoraIsolate]: a container owned by an isolate of its own, with the
/// same operations as `Future`s.
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:sqlite3/sqlite3.dart' show Database;

import 'container.dart';
import 'container_info.dart';
import 'encryption.dart';
import 'errors.dart';
import 'files.dart';
import 'node.dart';
import 'node_id.dart';
import 'preview.dart';
import 'signature.dart';
import 'sodium.dart';
import 'sources.dart';
import 'version.dart';

/// A container owned by one long-lived isolate of its own: the operations of
/// [AmqhoraContainer] and its groups, as `Future`s.
///
/// [AmqhoraContainer] is synchronous: every call does its file I/O, hashing
/// and encryption on the calling isolate. In a Flutter app that isolate
/// draws the UI, and a large read, a write, an import or unlocking with a
/// password (Argon2id) drops frames. [AmqhoraIsolate] runs the container on
/// another isolate; the caller's isolate only waits. Each call is one
/// message there and one back, so batch many small reads into one [run].
///
/// Calls start in the order they are made, each in its own transaction as
/// on [AmqhoraContainer]. A synchronous call runs to its end before the next
/// starts. An asynchronous one ([writeStream], [createFileFrom], [openRead],
/// an asynchronous [run] action) gives way while it waits, and later calls
/// run in between; await a call before making the next where the order
/// matters. Results and arguments are copied between the isolates. A
/// failure comes back as the same exception: an [AmqhoraException] with the
/// same code, a `SqliteException`, an [ArgumentError], a
/// [ContainerClosedException]. Clock, ID and random sources are set when the
/// container is opened ([open], [create], [spawn]) and live on the
/// container's isolate.
///
/// [AmqhoraIsolate.inline] runs the same API on the calling isolate, for
/// tests (Flutter widget tests, whose fake clock does not wait for other
/// isolates) and for command-line tools. It checks that every action and
/// result could be sent to another isolate, which copies them once; bytes,
/// text, numbers and `null` need no check and are not copied, so reading
/// content inline costs no copy.
final class AmqhoraIsolate {
  AmqhoraIsolate._(this._runner, this.info);

  final _Runner _runner;

  /// What the format records about the container; read when it was opened.
  final ContainerInfo info;

  /// Starts an isolate that calls [open] and owns the container it returns,
  /// until [close]. [open] runs on the new isolate: it may create the
  /// container's database, clock and sources there. An exception of [open]
  /// comes back from this call, and the isolate ends.
  static Future<AmqhoraIsolate> spawn(AmqhoraContainer Function() open, {String debugName = 'amqhora'}) async {
    final runner = await _IsolateRunner.start(open, debugName);
    try {
      return AmqhoraIsolate._(runner, await runner.run(_info));
    } catch (_) {
      // the first error is the one the caller gets
      await runner.close().then((_) {}, onError: (Object _) {});
      rethrow;
    }
  }

  /// [openContainer] on an isolate of its own: the parameters are those of
  /// [openContainer], [readOnly] and [requireLimits] included.
  static Future<AmqhoraIsolate> open(
    String path, {
    Clock clock = const SystemClock(),
    IdSource? ids,
    Sodium? sodium,
    RandomSource? random,
    int argon2MemoryKiB = defaultArgon2MemoryKiB,
    int argon2Passes = defaultArgon2Passes,
    bool readOnly = false,
    bool requireLimits = false,
    bool fullSync = false,
  }) => spawn(
    () => openContainer(
      path,
      clock: clock,
      ids: ids,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: argon2MemoryKiB,
      argon2Passes: argon2Passes,
      readOnly: readOnly,
      requireLimits: requireLimits,
      fullSync: fullSync,
    ),
  );

  /// [createContainer] on an isolate of its own, with its parameters.
  static Future<AmqhoraIsolate> create(
    String path, {
    Clock clock = const SystemClock(),
    IdSource? ids,
    String? createdBy,
    String? documentType,
    int chunkSize = defaultChunkSize,
    Sodium? sodium,
    RandomSource? random,
    int argon2MemoryKiB = defaultArgon2MemoryKiB,
    int argon2Passes = defaultArgon2Passes,
    bool fullSync = false,
  }) => spawn(
    () => createContainer(
      path,
      clock: clock,
      ids: ids,
      createdBy: createdBy,
      documentType: documentType,
      chunkSize: chunkSize,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: argon2MemoryKiB,
      argon2Passes: argon2Passes,
      fullSync: fullSync,
    ),
  );

  /// The API of this class on [container] on the calling isolate: every
  /// call runs at once, and its `Future` completes in a microtask. For tests
  /// and tools; [close] closes [container].
  factory AmqhoraIsolate.inline(AmqhoraContainer container) =>
      AmqhoraIsolate._(_InlineRunner(container), container.info);

  /// Runs [action] on the container's isolate and returns its result. Use it
  /// for several reads at once, in one [AmqhoraContainer.readTransaction],
  /// or for what this class does not offer. [action] is copied to the other
  /// isolate with what it captures, so it must not capture what cannot be
  /// sent there (an open file, a [ReceivePort], an object that holds one):
  /// a top-level function, or a closure made where nothing else is in scope,
  /// is safe. Its result is copied back.
  Future<T> run<T>(FutureOr<T> Function(AmqhoraContainer container) action) => _runner.run(action);

  /// Closes the container and ends its isolate. Calls made before it that
  /// are synchronous finish first. Calls still running then (an
  /// asynchronous [run], a [writeStream] still reading, an [openRead] stream
  /// not read to its end) fail with a [ContainerClosedException], and the
  /// transactions of writes among them are rolled back. Calls made after it
  /// fail with a [ContainerClosedException]. Calling it again, also while it
  /// runs, returns the same `Future`. [AmqhoraIsolate.inline] behaves the
  /// same.
  Future<void> close() => _runner.close();

  /// [AmqhoraContainer.openAppDatabase], opened on the calling isolate: a
  /// `Database` cannot move between isolates. The container's isolate only
  /// says which file to open.
  Future<Database> openAppDatabase({bool wal = false}) async =>
      openAppDatabaseAt(await run(appDatabaseTarget), wal: wal);

  // ---------------------------------------------------------------------------
  // Groups

  /// [AmqhoraContainer.trash].
  AmqhoraIsolateTrash get trash => AmqhoraIsolateTrash._(this);

  /// [AmqhoraContainer.properties].
  AmqhoraIsolateProperties get properties => AmqhoraIsolateProperties._(this);

  /// [AmqhoraContainer.nodeProperties].
  AmqhoraIsolateNodeProperties get nodeProperties => AmqhoraIsolateNodeProperties._(this);

  /// [AmqhoraContainer.extensions].
  AmqhoraIsolateExtensions get extensions => AmqhoraIsolateExtensions._(this);

  /// [AmqhoraContainer.search].
  AmqhoraIsolateSearch get search => AmqhoraIsolateSearch._(this);

  /// [AmqhoraContainer.previews].
  AmqhoraIsolatePreviews get previews => AmqhoraIsolatePreviews._(this);

  /// [AmqhoraContainer.encryption].
  AmqhoraIsolateEncryption get encryption => AmqhoraIsolateEncryption._(this);

  /// [AmqhoraContainer.signatures].
  AmqhoraIsolateSignatures get signatures => AmqhoraIsolateSignatures._(this);

  /// [AmqhoraContainer.maintenance].
  AmqhoraIsolateMaintenance get maintenance => AmqhoraIsolateMaintenance._(this);

  /// [AmqhoraContainer.exchange].
  AmqhoraIsolateExchange get exchange => AmqhoraIsolateExchange._(this);

  // ---------------------------------------------------------------------------
  // The tree

  /// [AmqhoraContainer.root].
  Future<AmqhoraNode> get root => run(_root);

  /// [AmqhoraContainer.node].
  Future<AmqhoraNode?> node(NodeId id) => run((c) => c.node(id));

  /// [AmqhoraContainer.role].
  Future<String?> role(NodeId id) => run((c) => c.role(id));

  /// [AmqhoraContainer.children].
  Future<List<AmqhoraNode>> children(NodeId parent, {bool includeDeleted = false}) =>
      run((c) => c.children(parent, includeDeleted: includeDeleted));

  /// [AmqhoraContainer.nodeAt].
  Future<AmqhoraNode?> nodeAt(String path) => run((c) => c.nodeAt(path));

  /// [AmqhoraContainer.pathOf].
  Future<String> pathOf(NodeId id) => run((c) => c.pathOf(id));

  /// [AmqhoraContainer.createFolder].
  Future<NodeId> createFolder(String name, {NodeId? into, bool sealedName = false}) =>
      run((c) => c.createFolder(name, into: into, sealedName: sealedName));

  /// [AmqhoraContainer.createFile].
  Future<NodeId> createFile(String name, {NodeId? into, bool sealedName = false}) =>
      run((c) => c.createFile(name, into: into, sealedName: sealedName));

  /// [AmqhoraContainer.rename].
  Future<void> rename(NodeId id, String name) => run((c) => c.rename(id, name));

  /// [AmqhoraContainer.move].
  Future<void> move(NodeId id, {required NodeId into, String? newName}) =>
      run((c) => c.move(id, into: into, newName: newName));

  /// [AmqhoraContainer.copy].
  Future<NodeId> copy(NodeId id, {required NodeId into, String? newName}) =>
      run((c) => c.copy(id, into: into, newName: newName));

  /// [AmqhoraContainer.setDeletable].
  Future<void> setDeletable(NodeId id, {required bool deletable}) =>
      run((c) => c.setDeletable(id, deletable: deletable));

  /// [AmqhoraContainer.setWritable].
  Future<void> setWritable(NodeId id, {required bool writable}) => run((c) => c.setWritable(id, writable: writable));

  /// [AmqhoraContainer.merge] with the copy [openOther] opens on the
  /// container's isolate, and closes again: two containers cannot be on two
  /// isolates and merge.
  Future<List<AmqhoraConflict>> merge(AmqhoraContainer Function() openOther) => run((c) {
    final other = openOther();
    final List<AmqhoraConflict> conflicts;
    try {
      conflicts = c.merge(other);
    } catch (_) {
      // the error of merging, not that of closing, is the one that counts
      try {
        other.close();
      } on Object {
        // ignored
      }
      rethrow;
    }
    other.close();
    return conflicts;
  });

  // ---------------------------------------------------------------------------
  // Content and versions

  /// [AmqhoraContainer.write].
  Future<VersionId> write(
    NodeId file,
    Uint8List content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) =>
      run((c) => c.write(file, content, mediaType: mediaType, comment: comment, createdBy: createdBy, sealed: sealed));

  /// [AmqhoraContainer.createFileWithContent].
  Future<NodeId> createFileWithContent(
    String name,
    Uint8List content, {
    NodeId? into,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => run(
    (c) => c.createFileWithContent(
      name,
      content,
      into: into,
      sealedName: sealedName,
      mediaType: mediaType,
      comment: comment,
      createdBy: createdBy,
      sealed: sealed,
    ),
  );

  /// [AmqhoraContainer.writeStream]: [content] is read on this isolate, one
  /// piece at a time as the container's isolate asks for it.
  Future<VersionId> writeStream(
    NodeId file,
    Stream<List<int>> content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => _runner.withInput(
    content,
    (c, input) =>
        c.writeStream(file, input, mediaType: mediaType, comment: comment, createdBy: createdBy, sealed: sealed),
  );

  /// [AmqhoraContainer.createFileFrom], with [content] as for [writeStream].
  Future<NodeId> createFileFrom(
    String name,
    Stream<List<int>> content, {
    NodeId? into,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => _runner.withInput(
    content,
    (c, input) => c.createFileFrom(
      name,
      input,
      into: into,
      sealedName: sealedName,
      mediaType: mediaType,
      comment: comment,
      createdBy: createdBy,
      sealed: sealed,
    ),
  );

  /// [AmqhoraContainer.writeStreamWith], with [content] as for
  /// [writeStream]. [then] runs on the container's isolate, so it is copied
  /// there as the action of [run] is, and its result is copied back.
  Future<(VersionId, T)> writeStreamWith<T>(
    NodeId file,
    Stream<List<int>> content,
    T Function(AmqhoraWriteTransaction tx, VersionId version) then, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => _runner.withInput(
    content,
    (c, input) => c.writeStreamWith(
      file,
      input,
      then,
      mediaType: mediaType,
      comment: comment,
      createdBy: createdBy,
      sealed: sealed,
    ),
  );

  /// [AmqhoraContainer.createFileFromWith], with [content] and [then] as for
  /// [writeStreamWith].
  Future<(NodeId, T)> createFileFromWith<T>(
    String name,
    Stream<List<int>> content,
    T Function(AmqhoraWriteTransaction tx, NodeId file, VersionId version) then, {
    NodeId? into,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => _runner.withInput(
    content,
    (c, input) => c.createFileFromWith(
      name,
      input,
      then,
      into: into,
      sealedName: sealedName,
      mediaType: mediaType,
      comment: comment,
      createdBy: createdBy,
      sealed: sealed,
    ),
  );

  /// [AmqhoraContainer.setHead].
  Future<void> setHead(NodeId file, VersionId version) => run((c) => c.setHead(file, version));

  /// [AmqhoraContainer.revert].
  Future<VersionId> revert(NodeId file, VersionId version, {String? comment, String? createdBy}) =>
      run((c) => c.revert(file, version, comment: comment, createdBy: createdBy));

  /// [AmqhoraContainer.read].
  Future<Uint8List?> read(NodeId file, {VersionId? version}) => run((c) => c.read(file, version: version));

  /// [AmqhoraContainer.openRead]: one chunk at a time, each read on the
  /// container's isolate when the stream asks for it.
  Stream<Uint8List> openRead(NodeId file, {VersionId? version, int start = 0, int? end}) =>
      _runner.output((c) => c.openRead(file, version: version, start: start, end: end));

  /// [AmqhoraContainer.version].
  Future<AmqhoraVersion?> version(VersionId id) => run((c) => c.version(id));

  /// [AmqhoraContainer.versions].
  Future<List<AmqhoraVersion>> versions(NodeId file) => run((c) => c.versions(file));

  /// [AmqhoraContainer.setKeepCopies].
  Future<void> setKeepCopies(NodeId file, int? copies) => run((c) => c.setKeepCopies(file, copies));
}

ContainerInfo _info(AmqhoraContainer c) => c.info;

AmqhoraNode _root(AmqhoraContainer c) => c.root;

/// [AmqhoraContainer.trash] of an [AmqhoraIsolate].
final class AmqhoraIsolateTrash {
  const AmqhoraIsolateTrash._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraTrash.delete].
  Future<void> delete(NodeId id) => _i.run((c) => c.trash.delete(id));

  /// [AmqhoraTrash.restore].
  Future<void> restore(NodeId id, {String? newName}) => _i.run((c) => c.trash.restore(id, newName: newName));

  /// [AmqhoraTrash.purge].
  Future<void> purge(NodeId id) => _i.run((c) => c.trash.purge(id));

  /// [AmqhoraTrash.empty].
  Future<void> empty() => _i.run((c) => c.trash.empty());

  /// [AmqhoraTrash.contains].
  Future<bool> contains(NodeId id) => _i.run((c) => c.trash.contains(id));

  /// [AmqhoraTrash.deleteVersion].
  Future<void> deleteVersion(NodeId file, VersionId version) => _i.run((c) => c.trash.deleteVersion(file, version));

  /// [AmqhoraTrash.restoreVersion].
  Future<void> restoreVersion(NodeId file, VersionId version) => _i.run((c) => c.trash.restoreVersion(file, version));
}

/// [AmqhoraContainer.properties] of an [AmqhoraIsolate].
final class AmqhoraIsolateProperties {
  const AmqhoraIsolateProperties._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraProperties.get].
  Future<String?> get(String key) => _i.run((c) => c.properties.get(key));

  /// [AmqhoraProperties.all].
  Future<Map<String, String>> get all => _i.run(_allProperties);

  /// [AmqhoraProperties.set].
  Future<void> set(String key, String value) => _i.run((c) => c.properties.set(key, value));

  /// [AmqhoraProperties.remove].
  Future<void> remove(String key) => _i.run((c) => c.properties.remove(key));
}

Map<String, String> _allProperties(AmqhoraContainer c) => c.properties.all;

/// [AmqhoraContainer.nodeProperties] of an [AmqhoraIsolate].
final class AmqhoraIsolateNodeProperties {
  const AmqhoraIsolateNodeProperties._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraNodeProperties.get].
  Future<String?> get(NodeId node, String key) => _i.run((c) => c.nodeProperties.get(node, key));

  /// [AmqhoraNodeProperties.all].
  Future<Map<String, String>> all(NodeId node) => _i.run((c) => c.nodeProperties.all(node));

  /// [AmqhoraNodeProperties.set].
  Future<void> set(NodeId node, String key, String value) => _i.run((c) => c.nodeProperties.set(node, key, value));

  /// [AmqhoraNodeProperties.remove].
  Future<void> remove(NodeId node, String key) => _i.run((c) => c.nodeProperties.remove(node, key));
}

/// [AmqhoraContainer.extensions] of an [AmqhoraIsolate].
final class AmqhoraIsolateExtensions {
  const AmqhoraIsolateExtensions._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraExtensions.register].
  Future<void> register(String name, {required String purpose, String? owner}) =>
      _i.run((c) => c.extensions.register(name, purpose: purpose, owner: owner));

  /// [AmqhoraExtensions.get].
  Future<AmqhoraExtension?> get(String name) => _i.run((c) => c.extensions.get(name));

  /// [AmqhoraExtensions.all].
  Future<List<AmqhoraExtension>> get all => _i.run(_allExtensions);

  /// [AmqhoraExtensions.remove].
  Future<void> remove(String name) => _i.run((c) => c.extensions.remove(name));
}

List<AmqhoraExtension> _allExtensions(AmqhoraContainer c) => c.extensions.all;

/// [AmqhoraContainer.search] of an [AmqhoraIsolate].
final class AmqhoraIsolateSearch {
  const AmqhoraIsolateSearch._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraSearch.query].
  Future<List<AmqhoraSearchHit>> query(String query, {int limit = defaultSearchLimit}) =>
      _i.run((c) => c.search.query(query, limit: limit));

  /// [AmqhoraSearch.refresh].
  Future<void> refresh() => _i.run((c) => c.search.refresh());

  /// [AmqhoraSearch.drop].
  Future<void> drop() => _i.run((c) => c.search.drop());
}

/// [AmqhoraContainer.previews] of an [AmqhoraIsolate].
final class AmqhoraIsolatePreviews {
  const AmqhoraIsolatePreviews._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraPreviews.set].
  Future<void> set(NodeId node, Uint8List image, {required int maxPx}) =>
      _i.run((c) => c.previews.set(node, image, maxPx: maxPx));

  /// [AmqhoraPreviews.get].
  Future<AmqhoraPreview?> get(NodeId node, {int minPx = 0}) => _i.run((c) => c.previews.get(node, minPx: minPx));

  /// [AmqhoraPreviews.all].
  Future<List<AmqhoraPreview>> all(NodeId node) => _i.run((c) => c.previews.all(node));

  /// [AmqhoraPreviews.remove].
  Future<void> remove(NodeId node) => _i.run((c) => c.previews.remove(node));

  /// [AmqhoraPreviews.setContainer].
  Future<void> setContainer(Uint8List image, {required int maxPx}) =>
      _i.run((c) => c.previews.setContainer(image, maxPx: maxPx));

  /// [AmqhoraPreviews.container].
  Future<AmqhoraPreview?> container({int minPx = 0}) => _i.run((c) => c.previews.container(minPx: minPx));

  /// [AmqhoraPreviews.useAsContainer].
  Future<void> useAsContainer(NodeId node) => _i.run((c) => c.previews.useAsContainer(node));
}

/// [AmqhoraContainer.encryption] of an [AmqhoraIsolate]. Argon2id runs on the
/// container's isolate.
final class AmqhoraIsolateEncryption {
  const AmqhoraIsolateEncryption._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraEncryption.addPassword].
  Future<NodeId> addPassword(String password, {String? label}) =>
      _i.run((c) => c.encryption.addPassword(password, label: label));

  /// [AmqhoraEncryption.addKey].
  Future<NodeId> addKey(Uint8List key, {String? label}) => _i.run((c) => c.encryption.addKey(key, label: label));

  /// [AmqhoraEncryption.removeKey].
  Future<void> removeKey(NodeId id) => _i.run((c) => c.encryption.removeKey(id));

  /// [AmqhoraEncryption.keys].
  Future<List<AmqhoraKeyInfo>> get keys => _i.run(_keys);

  /// [AmqhoraEncryption.unlock].
  Future<void> unlock(String password) => _i.run((c) => c.encryption.unlock(password));

  /// [AmqhoraEncryption.unlockWithKey].
  Future<void> unlockWithKey(Uint8List key) => _i.run((c) => c.encryption.unlockWithKey(key));

  /// [AmqhoraEncryption.lock].
  Future<void> lock() => _i.run((c) => c.encryption.lock());

  /// [AmqhoraEncryption.isUnlocked].
  Future<bool> get isUnlocked => _i.run(_isUnlocked);

  /// [AmqhoraEncryption.seal].
  Future<void> seal(NodeId node) => _i.run((c) => c.encryption.seal(node));

  /// [AmqhoraEncryption.rekeyWithPassword].
  Future<NodeId> rekeyWithPassword(String password, {String? label}) =>
      _i.run((c) => c.encryption.rekeyWithPassword(password, label: label));

  /// [AmqhoraEncryption.rekeyWithKey].
  Future<NodeId> rekeyWithKey(Uint8List key, {String? label}) =>
      _i.run((c) => c.encryption.rekeyWithKey(key, label: label));
}

bool _isUnlocked(AmqhoraContainer c) => c.encryption.isUnlocked;

List<AmqhoraKeyInfo> _keys(AmqhoraContainer c) => c.encryption.keys;

/// [AmqhoraContainer.signatures] of an [AmqhoraIsolate]. The key signs on
/// the container's isolate.
final class AmqhoraIsolateSignatures {
  const AmqhoraIsolateSignatures._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraSignatures.signVersion].
  Future<SignatureId> signVersion(NodeId file, VersionId version, AmqhoraSigningKey key, {String? signer}) =>
      _i.run((c) => c.signatures.signVersion(file, version, key, signer: signer));

  /// [AmqhoraSignatures.signContainer].
  Future<SignatureId> signContainer(AmqhoraSigningKey key, {String? signer}) =>
      _i.run((c) => c.signatures.signContainer(key, signer: signer));

  /// [AmqhoraSignatures.verify].
  Future<SignatureStatus> verify(SignatureId id) => _i.run((c) => c.signatures.verify(id));

  /// [AmqhoraSignatures.all].
  Future<List<AmqhoraSignature>> get all => _i.run(_signatures);

  /// [AmqhoraSignatures.ofVersion].
  Future<List<AmqhoraSignature>> ofVersion(VersionId version) => _i.run((c) => c.signatures.ofVersion(version));
}

List<AmqhoraSignature> _signatures(AmqhoraContainer c) => c.signatures.all;

/// [AmqhoraContainer.maintenance] of an [AmqhoraIsolate].
final class AmqhoraIsolateMaintenance {
  const AmqhoraIsolateMaintenance._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraMaintenance.check].
  Future<List<AmqhoraProblem>> check({bool content = true}) => _i.run((c) => c.maintenance.check(content: content));

  /// [AmqhoraMaintenance.repair].
  Future<List<AmqhoraProblem>> repair({bool content = true}) => _i.run((c) => c.maintenance.repair(content: content));

  /// [AmqhoraMaintenance.compact].
  Future<int> compact() => _i.run((c) => c.maintenance.compact());

  /// [AmqhoraMaintenance.cleanCopy].
  Future<void> cleanCopy(String path, {bool history = false}) =>
      _i.run((c) => c.maintenance.cleanCopy(path, history: history));

  /// [AmqhoraMaintenance.collectGarbage].
  Future<void> collectGarbage() => _i.run((c) => c.maintenance.collectGarbage());

  /// [AmqhoraMaintenance.dump].
  Future<Map<String, Object?>> dump() => _i.run((c) => c.maintenance.dump());
}

/// [AmqhoraContainer.exchange] of an [AmqhoraIsolate].
final class AmqhoraIsolateExchange {
  const AmqhoraIsolateExchange._(this._i);

  final AmqhoraIsolate _i;

  /// [AmqhoraExchange.exportTo].
  Future<int> exportTo(String path, {required AmqhoraArchive format, NodeId? from}) =>
      _i.run((c) => c.exchange.exportTo(path, format: format, from: from));

  /// [AmqhoraExchange.importFrom]. [mediaTypeOf] runs on the container's
  /// isolate, so it must be sendable there (see [AmqhoraIsolate.run]).
  Future<int> importFrom(
    String path, {
    required AmqhoraArchive format,
    NodeId? into,
    bool sealed = false,
    String Function(String path)? mediaTypeOf,
  }) =>
      _i.run((c) => c.exchange.importFrom(path, format: format, into: into, sealed: sealed, mediaTypeOf: mediaTypeOf));
}

// -----------------------------------------------------------------------------
// Where the calls run

abstract interface class _Runner {
  Future<T> run<T>(FutureOr<T> Function(AmqhoraContainer c) action);

  /// The stream [open] gives on the container's isolate.
  Stream<Uint8List> output(Stream<Uint8List> Function(AmqhoraContainer c) open);

  /// [action] with [input], a stream on this isolate.
  Future<T> withInput<T>(
    Stream<List<int>> input,
    FutureOr<T> Function(AmqhoraContainer c, Stream<List<int>> input) action,
  );

  Future<void> close();
}

/// Everything on the calling isolate. Actions and their results are checked
/// as the isolate would check them, so that what works inline also works
/// on an isolate of its own. [close] fails the calls still running, as on an
/// isolate of its own.
final class _InlineRunner implements _Runner {
  _InlineRunner(this._c);

  final AmqhoraContainer _c;
  var _closed = false;
  Future<void>? _closing;

  /// The calls still running: [close] fails them.
  final _running = <Completer<Object?>>{};

  AmqhoraContainer get _open => _closed ? throw const ContainerClosedException() : _c;

  /// The result of [call], unless [close] comes first. [call] runs at once,
  /// as a request on the container's isolate would: if it settles at once
  /// (a synchronous action), its result or error stands, even if [close]
  /// follows before the caller looks; only a call still waiting fails with
  /// [ContainerClosedException]. Errors come back in the future, never
  /// thrown here.
  Future<T> _track<T>(FutureOr<T> Function() call) {
    final FutureOr<T> r;
    try {
      r = call();
    } catch (e, s) {
      return Future.error(e, s);
    }
    if (r is! Future) return Future.value(r);
    final done = Completer<Object?>();
    _running.add(done);
    (r as Future<Object?>).then(
      (r) {
        if (_running.remove(done)) done.complete(r);
      },
      onError: (Object e, StackTrace s) {
        if (_running.remove(done)) done.completeError(e, s);
      },
    );
    return done.future.then((r) => r as T);
  }

  /// [action] on the container, checked as the isolate would check it.
  FutureOr<T> _checked<T>(FutureOr<T> Function() action) {
    final result = action();
    if (result is Future) {
      return (result as Future<Object?>).then((r) {
        _checkSendable(r);
        return r as T;
      });
    }
    _checkSendable(result);
    return result;
  }

  @override
  Future<T> run<T>(FutureOr<T> Function(AmqhoraContainer c) action) => _track(() {
    final c = _open;
    _checkSendable(action);
    return _checked(() => action(c));
  });

  @override
  Stream<Uint8List> output(Stream<Uint8List> Function(AmqhoraContainer c) open) async* {
    final c = _open;
    _checkSendable(open);
    final chunks = StreamIterator(open(c));
    try {
      while (await _track(chunks.moveNext)) {
        yield chunks.current;
      }
    } finally {
      unawaited(chunks.cancel().then((_) {}, onError: (_) {}));
    }
  }

  @override
  Future<T> withInput<T>(
    Stream<List<int>> input,
    FutureOr<T> Function(AmqhoraContainer c, Stream<List<int>> input) action,
  ) {
    final tracked = _Tracked(input);
    return _track(() {
      final c = _open;
      _checkSendable(action);
      return _checked(() => action(c, tracked));
    }).whenComplete(tracked.cancelUnread);
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final running = [..._running];
    _running.clear();
    for (final call in running) {
      call.completeError(const ContainerClosedException());
    }
    _c.close();
  }
}

/// The caller's input to a streamed call, which knows whether it was read.
/// A call that ends without reading it (a check failed first) cancels it,
/// so that its source learns that nobody will (a `StreamController`'s
/// `onCancel`, a file closed).
final class _Tracked extends Stream<List<int>> {
  _Tracked(this._input);

  final Stream<List<int>> _input;
  var _listened = false;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _listened = true;
    return _input.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  /// Listens to the input and cancels at once, if nothing read it.
  void cancelUnread() {
    if (_listened) return;
    _listened = true;
    unawaited(_input.listen(null, onError: (Object _) {}).cancel().then((_) {}, onError: (Object _) {}));
  }
}

/// Throws the [ArgumentError] of [SendPort.send] if [message] cannot be sent
/// to another isolate. The message itself goes nowhere.
void _checkSendable(Object? message) {
  // always sendable: no need to copy them to see
  if (message == null || message is bool || message is num || message is String || message is TypedData) return;
  final port = RawReceivePort();
  try {
    port.sendPort.send(message);
  } finally {
    port.close();
  }
}

/// A request to the container's isolate: its number and what to run.
typedef _Request = (int, FutureOr<Object?> Function(AmqhoraContainer c));

/// What the action of [_IsolateRunner.close] returns: the container's
/// isolate then closes the container and ends.
final class _Close {
  const _Close();
}

_Close _closeAction(AmqhoraContainer c) => const _Close();

/// The container on an isolate of its own. Requests go there with a number;
/// answers come back with it: `(id, true, result)` or `(id, false, error,
/// stack trace)`. Number 0 is the answer to starting: the port for requests.
final class _IsolateRunner implements _Runner {
  _IsolateRunner._(this._answers);

  final ReceivePort _answers;
  late final SendPort _requests;
  final _pending = <int, Completer<Object?>>{};
  var _next = 0;
  var _closed = false;
  Completer<void>? _ended;
  Future<void>? _closing;

  static Future<_IsolateRunner> start(AmqhoraContainer Function() open, String debugName) async {
    final answers = ReceivePort('$debugName answers');
    final runner = _IsolateRunner._(answers);
    final started = Completer<Object?>();
    runner._pending[0] = started;
    answers.listen(runner._answer);
    try {
      await Isolate.spawn(
        _serve,
        (answers.sendPort, open),
        debugName: debugName,
        onExit: answers.sendPort,
        onError: answers.sendPort,
      );
      runner._requests = await started.future as SendPort;
    } catch (_) {
      // the caller gets this error alone: if spawning failed, nobody waits
      // for the answer to starting
      runner._pending.remove(0);
      runner._end(StateError('The container did not open'));
      rethrow;
    }
    return runner;
  }

  void _answer(Object? message) {
    switch (message) {
      case (final int id, true, final Object? result):
        _pending.remove(id)?.complete(result);
      case (final int id, false, final Object error, final String stack):
        _pending.remove(id)?.completeError(error, StackTrace.fromString(stack));
      case null:
        // the isolate ended
        _end(const ContainerClosedException());
      case [final Object? error, final Object? stack]:
        // an error nothing on the isolate caught, which ends it
        _end(RemoteError('$error', '$stack'));
    }
  }

  /// Fails what is still waiting with [error], once the isolate is gone.
  void _end(Object error) {
    _closed = true;
    for (final c in _pending.values) {
      c.completeError(error);
    }
    _pending.clear();
    _answers.close();
    if (_ended case final ended? when !ended.isCompleted) ended.complete();
  }

  @override
  Future<T> run<T>(FutureOr<T> Function(AmqhoraContainer c) action) {
    if (_closed) return Future.error(const ContainerClosedException());
    final id = ++_next;
    final done = Completer<Object?>();
    _pending[id] = done;
    try {
      _requests.send((id, action));
    } catch (e, s) {
      // an action that cannot be sent: nothing went to the isolate
      _pending.remove(id);
      return Future.error(e, s);
    }
    return done.future.then((r) => r as T);
  }

  @override
  Stream<Uint8List> output(Stream<Uint8List> Function(AmqhoraContainer c) open) async* {
    final id = await run(_openOutput(open));
    var done = false;
    try {
      while (true) {
        final chunk = await run(_nextOutput(id));
        if (chunk == null) {
          done = true;
          return;
        }
        yield chunk;
      }
    } catch (_) {
      done = true; // the stream on the other isolate ended with the error
      rethrow;
    } finally {
      if (!done) unawaited(run(_cancelOutput(id)).then((_) {}, onError: (_) {}));
    }
  }

  @override
  Future<T> withInput<T>(
    Stream<List<int>> input,
    FutureOr<T> Function(AmqhoraContainer c, Stream<List<int>> input) action,
  ) async {
    final pulls = ReceivePort('input');
    final tracked = _Tracked(input);
    final pieces = StreamIterator(tracked);
    // one piece per request: the other isolate asks for the next when it
    // has taken the last one
    pulls.listen((reply) async {
      final port = reply as SendPort;
      try {
        port.send(await pieces.moveNext() ? _bytes(pieces.current) : null);
      } catch (e, s) {
        _sendError(port, e, s);
      }
    });
    try {
      return await run(_withPulled(pulls.sendPort, action));
    } finally {
      pulls.close();
      unawaited(pieces.cancel().then((_) {}, onError: (_) {}));
      tracked.cancelUnread();
    }
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    final ended = _ended = Completer<void>();
    final closed = run<Object?>(_closeAction);
    (Object, StackTrace)? failed;
    try {
      await closed;
    } on ContainerClosedException {
      // the isolate ended before it answered
    } catch (e, s) {
      failed = (e, s); // closing the container failed; the isolate ends anyway
    }
    await ended.future;
    if (failed case (final e, final s)) Error.throwWithStackTrace(e, s);
  }
}

/// The serving loop on the container's isolate.
Future<void> _serve((SendPort, AmqhoraContainer Function()) start) async {
  final (answers, open) = start;
  final requests = ReceivePort('requests');
  final AmqhoraContainer c;
  try {
    c = open();
  } catch (e, s) {
    _sendError(answers, e, s, id: 0);
    requests.close();
    return;
  }
  answers.send((0, true, requests.sendPort));
  await for (final message in requests) {
    final (id, action) = message as _Request;
    final Object? result;
    try {
      // synchronous actions run here, in the order they came
      final r = action(c);
      if (r is _Close) {
        Object answer = (id, true, null);
        try {
          c.close();
        } catch (e, s) {
          answer = _errorAnswer(e, s, id: id); // the caller gets it
        }
        requests.close();
        // ends the isolate also if an action left a port open, and if
        // closing failed
        Isolate.exit(answers, answer);
      }
      if (r is! Future) {
        _sendResult(answers, id, r);
        continue;
      }
      result = r;
    } catch (e, s) {
      _sendError(answers, e, s, id: id);
      continue;
    }
    // an asynchronous one runs on while the next requests are served
    unawaited(
      (result as Future<Object?>).then(
        (r) => _sendResult(answers, id, r),
        onError: (Object e, StackTrace s) => _sendError(answers, e, s, id: id),
      ),
    );
  }
}

void _sendResult(SendPort answers, int id, Object? result) {
  try {
    answers.send((id, true, result));
  } catch (e, s) {
    _sendError(answers, e, s, id: id); // a result that cannot be sent
  }
}

/// Sends [error] to [port]: as `(id, false, error, stack)` with an [id],
/// else as `(error, stack)`; as a [RemoteError] if the error itself cannot
/// be sent.
void _sendError(SendPort port, Object error, StackTrace stack, {int? id}) {
  Object message(Object e) => id == null ? (e, '$stack') : (id, false, e, '$stack');
  try {
    port.send(message(error));
  } catch (_) {
    port.send(message(RemoteError('$error', '$stack')));
  }
}

/// The answer that fails call [id] with [error], as a [RemoteError] if
/// [error] cannot be sent.
Object _errorAnswer(Object error, StackTrace stack, {required int id}) {
  try {
    _checkSendable(error);
    return (id, false, error, '$stack');
  } on Object {
    return (id, false, RemoteError('$error', '$stack'), '$stack');
  }
}

Uint8List _bytes(List<int> piece) => piece is Uint8List ? piece : Uint8List.fromList(piece);

// Streams the container's isolate gives: by number, read one chunk per
// request. Each isolate has its own.
final _outputs = <int, StreamIterator<Uint8List>>{};
var _nextOutputId = 0;

FutureOr<int> Function(AmqhoraContainer c) _openOutput(Stream<Uint8List> Function(AmqhoraContainer c) open) => (c) {
  final id = ++_nextOutputId;
  _outputs[id] = StreamIterator(open(c));
  return id;
};

FutureOr<Uint8List?> Function(AmqhoraContainer c) _nextOutput(int id) => (_) async {
  final it = _outputs[id];
  if (it == null) throw StateError('The stream is closed');
  try {
    if (await it.moveNext()) return it.current;
  } catch (_) {
    _outputs.remove(id);
    rethrow;
  }
  _outputs.remove(id);
  return null;
};

FutureOr<void> Function(AmqhoraContainer c) _cancelOutput(int id) =>
    (_) => _outputs.remove(id)?.cancel();

/// [action] with a stream whose pieces come from the other isolate through
/// [pulls], one per request.
FutureOr<T> Function(AmqhoraContainer c) _withPulled<T>(
  SendPort pulls,
  FutureOr<T> Function(AmqhoraContainer c, Stream<List<int>> input) action,
) =>
    (c) => action(c, _pulled(pulls));

Stream<List<int>> _pulled(SendPort pulls) async* {
  final replies = ReceivePort('pieces');
  final answers = StreamIterator(replies);
  try {
    while (true) {
      pulls.send(replies.sendPort);
      if (!await answers.moveNext()) return;
      switch (answers.current) {
        case null:
          return;
        case final Uint8List piece:
          yield piece;
        case (final Object error, final String stack):
          Error.throwWithStackTrace(error, StackTrace.fromString(stack));
      }
    }
  } finally {
    replies.close();
  }
}
