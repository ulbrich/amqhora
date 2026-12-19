part of 'container.dart';

// The values a reader takes from a row, checked against the schema's domain
// (its CHECK constraints): a file opened read-only is not checked against
// them on open (SPECIFICATION R10), so a value outside it is damage that each
// read reports as `CORRUPT` instead of handing it on. Rows are as
// [AmqhoraContainer._exact] or [AmqhoraContainer._select] read them; the
// checks look only at the columns a row has.

/// The one algorithm of `blobs.encryption` and `previews.encryption`.
const _sealedWith = 'xchacha20poly1305';

void _checkRow(bool ok, String table) {
  if (!ok) _fail(AmqhoraErrorCode.corrupt, 'A row of $table is damaged');
}

bool _isFlag(Object? v) => v == 0 || v == 1;

bool _isId(Object? v) => v is Uint8List && v.length == 16;

bool _isOptionalId(Object? v) => v == null || _isId(v);

/// Text of [min] to [max] UTF-8 bytes.
bool _isText(Object? v, int min, int max) {
  if (v is! String) return false;
  final length = utf8Length(v);
  return length != null && length >= min && length <= max;
}

/// `NULL`, sealed bytes, or text of at most [max] UTF-8 bytes.
bool _isNote(Object? v, int max) => v == null || v is Uint8List || _isText(v, 0, max);

/// A row of `nodes` (every column of [AmqhoraContainer._nodeSelect]).
void _checkNodeRow(Map<String, Object?> row) {
  final type = row['type'], name = row['name'], mac = row['name_mac'], keep = row['keep_copies'];
  final isRoot = type == 'root';
  final ok =
      _isId(row['id']) &&
      _isOptionalId(row['parent_id']) &&
      _isOptionalId(row['head_version_id']) &&
      (isRoot || type == 'folder' || type == 'file') &&
      isRoot == (row['parent_id'] == null) &&
      _isFlag(row['is_writable']) &&
      _isFlag(row['is_deletable']) &&
      (keep == null || (keep is int && keep >= 0)) &&
      (type == 'file' || (row['head_version_id'] == null && keep == 0)) &&
      (isRoot
          ? name == '' && row['deleted_at'] == null
          : (name is String && mac == null && isValidName(name)) ||
                (name is Uint8List && mac is Uint8List && mac.length == 32));
  _checkRow(ok, 'nodes');
}

/// A row of `versions` with the size and encryption of its blob (every
/// column of [AmqhoraContainer._versionSelect]).
void _checkVersionRow(Map<String, Object?> row) {
  final size = row['size'], encryption = row['encryption'];
  if (size == null) _fail(AmqhoraErrorCode.corrupt, 'The content of version ${_hex(row['id'])} is missing');
  final ok =
      size is int &&
      size >= 0 &&
      (encryption == null || encryption == _sealedWith) &&
      _isId(row['id']) &&
      _isId(row['node_id']) &&
      _isOptionalId(row['parent_id']) &&
      row['blob_hash'] is Uint8List &&
      (row['blob_hash'] as Uint8List).length == 32 &&
      _isStoredVersion(row['version']) &&
      _isStoredMediaType(row['media_type']) &&
      _isNote(row['comment'], maxCommentBytes) &&
      _isNote(row['created_by'], maxCreatedByBytes);
  _checkRow(ok, 'versions');
}

/// A version string as the schema's CHECK allows it: at most 255 bytes,
/// digits and dots, starting with 1 to 9, no `..`, no `.0`, no `.` at the end.
bool _isStoredVersion(Object? v) =>
    v is String &&
    v.length <= maxVersionBytes &&
    _storedVersion.hasMatch(v) &&
    !v.contains('..') &&
    !v.contains('.0') &&
    !v.endsWith('.');

final _storedVersion = RegExp(r'^[1-9][0-9.]*$');

/// A media type as the schema's CHECK allows it, which is less than
/// [isValidMediaType] asks of a new one: at most 255 bytes, `GLOB
/// '[A-Za-z0-9]*/[A-Za-z0-9]*'`.
bool _isStoredMediaType(Object? v) => v is String && _isText(v, 0, maxMediaTypeBytes) && _storedMediaType.hasMatch(v);

final _storedMediaType = RegExp(r'^[A-Za-z0-9][\s\S]*/[A-Za-z0-9]');

/// The extended result code of a broken CHECK constraint.
const _sqliteConstraintCheck = 275;

/// A row of `blobs` with its `size`, `compression`, `encryption` and, if
/// read, its `hash`.
T _blobDomainRow<T extends Map<String, Object?>>(T row) {
  final hash = row['hash'], size = row['size'], compression = row['compression'], encryption = row['encryption'];
  _checkRow(
    (hash == null || (hash is Uint8List && hash.length == 32)) &&
        (size is int && size >= 0) &&
        (compression == null || compression == 'deflate') &&
        (encryption == null || encryption == _sealedWith),
    'blobs',
  );
  return row;
}

/// [_blobDomainRow] for reading the content; whether it is sealed.
/// Compressed content is for a newer version of this library
/// (`UNSUPPORTED_VERSION`).
bool _checkBlobRow(Map<String, Object?> row) {
  final compression = _blobDomainRow(row)['compression'];
  if (compression != null) {
    _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed content needs a newer version of this library');
  }
  return row['encryption'] != null;
}

/// A row of `blob_chunks`: its sequence number and plain size.
(int, int) _checkChunkRow(Object? seq, Object? size) {
  _checkRow(seq is int && seq >= 0 && size is int && size >= 1 && size <= maxChunkSize, 'blob_chunks');
  return (seq as int, size as int);
}

/// A property of the container: a key of 1 to 255 bytes, a text value of
/// at most 64 KiB.
T _containerPropertyRow<T extends Map<String, Object?>>(T row) => _propertyRow(row, 'container_properties');

/// A property of a node: as one of the container, or sealed bytes.
T _nodePropertyRow<T extends Map<String, Object?>>(T row) => _propertyRow(row, 'node_properties');

/// A property of a node as a merge reads it: a text value as its bytes,
/// with `value_is_text`.
T _rawNodePropertyRow<T extends Map<String, Object?>>(T row) {
  final value = row['value'];
  _checkRow(
    _isId(row['node_id']) &&
        _isText(row['key'], 1, maxPropertyKeyBytes) &&
        (row['value_is_text'] != 1 || (value is Uint8List && value.length <= maxPropertyValueBytes)),
    'node_properties',
  );
  return row;
}

T _propertyRow<T extends Map<String, Object?>>(T row, String table) {
  final value = row['value'];
  _checkRow(
    _isText(row['key'], 1, maxPropertyKeyBytes) && (value is! String || _isText(value, 0, maxPropertyValueBytes)),
    table,
  );
  return row;
}

/// A row of `previews`.
T _previewRow<T extends Map<String, Object?>>(T row) {
  final maxPx = row['max_px'], encryption = row['encryption'];
  _checkRow(
    _isId(row['node_id']) &&
        maxPx is int &&
        maxPx >= minPreviewPx &&
        maxPx <= maxPreviewPx &&
        const ['image/png', 'image/jpeg', 'image/webp'].contains(row['media_type']) &&
        (encryption == null || encryption == _sealedWith),
    'previews',
  );
  return row;
}

/// A row of `signatures`; the signer may be read as text or as its bytes.
T _signatureRow<T extends Map<String, Object?>>(T row) {
  final scope = row['scope'], scheme = row['scheme'], signer = row['signer'];
  final key = row['public_key'], signature = row['signature'];
  _checkRow(
    _isId(row['id']) &&
        _isOptionalId(row['version_id']) &&
        (scope == 'version' || scope == 'container') &&
        (scheme == 'ed25519' || scheme == 'cms') &&
        (scope == 'version') == (row['version_id'] != null) &&
        (scheme != 'ed25519' ||
            (key is Uint8List && key.length == 32 && signature is Uint8List && signature.length == 64)) &&
        (signer == null ||
            (signer is Uint8List ? signer.length <= maxCreatedByBytes : _isText(signer, 0, maxCreatedByBytes))),
    'signatures',
  );
  return row;
}

/// A row of `tombstones`.
T _tombstoneRow<T extends Map<String, Object?>>(T row) {
  final kind = row['kind'], node = row['node_id'], version = row['version'];
  _checkRow(
    _isId(row['id']) &&
        (kind == 'node' ? node == null && version == null : kind == 'version' && _isId(node) && version is String),
    'tombstones',
  );
  return row;
}

/// A row of `extension_tables`.
T _extensionRow<T extends Map<String, Object?>>(T row) {
  final name = row['name'], owner = row['owner'];
  _checkRow(
    name is String &&
        isValidExtensionName(name) &&
        _isText(row['purpose'], 1, _maxExtensionPurposeBytes) &&
        (owner == null || _isText(owner, 1, _maxExtensionOwnerBytes)),
    'extension_tables',
  );
  return row;
}

/// A row of `encryption_keys`; the label may be read as text or as its
/// bytes, and is checked only if the row has it.
T _keyRow<T extends Map<String, Object?>>(T row) {
  final kdf = row['kdf'], label = row['label'];
  _checkRow(
    _isId(row['id']) &&
        _isId(row['key_id']) &&
        (kdf == 'argon2id' || kdf == 'raw') &&
        (kdf == 'argon2id') == (row['kdf_params'] != null) &&
        (label == null || (label is Uint8List ? label.length <= 1024 : _isText(label, 0, 1024))),
    'encryption_keys',
  );
  return row;
}
