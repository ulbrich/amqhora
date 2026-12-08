/// Limits and checks of the specification (`spec/Amqhora/Basic.lean`).
library;

const maxNameBytes = 255;
const maxMediaTypeBytes = 255;
const maxCommentBytes = 65536;
const maxCreatedByBytes = 1024;
const maxPropertyKeyBytes = 255;
const maxPropertyValueBytes = 65536;

/// The deepest a node may be: the root has depth 0, a node in the root 1.
const maxDepth = 255;

/// The longest version string; the schema's CHECK constraint enforces it too.
const maxVersionBytes = 255;

/// The UTF-8 length of [s], or `null` if it is not valid Unicode (a lone
/// surrogate).
int? utf8Length(String s) {
  var length = 0;
  for (final r in s.runes) {
    if (r >= 0xD800 && r <= 0xDFFF) return null;
    length += r < 0x80 ? 1 : (r < 0x800 ? 2 : (r < 0x10000 ? 3 : 4));
  }
  return length;
}

/// Whether a name is allowed: 1 to 255 UTF-8 bytes, not `.` or `..`, no `/`,
/// no C0 control characters or DEL. Names are stored and compared exactly as given; pass
/// them in Unicode NFC.
bool isValidName(String name) {
  final length = utf8Length(name);
  return length != null &&
      length >= 1 &&
      length <= maxNameBytes &&
      name != '.' &&
      name != '..' &&
      name.runes.every((r) => r != 0x2F && r >= 0x20 && r != 0x7F);
}

/// Whether [mediaType] is `type/subtype`, optionally followed by `;` and
/// parameters in printable ASCII, at most 255 bytes, e.g.
/// `text/plain; charset=utf-8`.
bool isValidMediaType(String mediaType) {
  final length = utf8Length(mediaType);
  if (length == null || length > maxMediaTypeBytes) return false;
  final parts = mediaType.split(';');
  final main = parts.first.split('/');
  return main.length == 2 &&
      _isMediaTypeName(main[0]) &&
      _isMediaTypeName(main[1]) &&
      parts.skip(1).every((p) => p.codeUnits.every((c) => c >= 0x20 && c <= 0x7E));
}

final _mediaTypeName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9!#$&^_.+\-]*$');

bool _isMediaTypeName(String s) => _mediaTypeName.hasMatch(s);
