import 'dart:math';
import 'dart:typed_data';

import 'node_id.dart';

/// Where a container gets the current time from. The container stores
/// milliseconds; finer parts are dropped.
///
/// Replaceable so tests can expect exact results (requirement I3, SPECIFICATION section 8.3).
abstract interface class Clock {
  DateTime now();
}

/// The system clock.
final class SystemClock implements Clock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now().toUtc();
}

/// Where a container gets new IDs from.
///
/// Replaceable so tests can expect exact results (requirement I3, SPECIFICATION section 8.3).
abstract interface class IdSource {
  NodeId next();
}

/// UUIDv7 (RFC 9562): 48 bits of Unix milliseconds, then random bits.
///
/// Its IDs only grow: within one millisecond, or if the clock goes back, the
/// next ID is the last one plus one (RFC 9562, section 6.2), so IDs sort in
/// the order they were made.
final class UuidV7Source implements IdSource {
  UuidV7Source({Clock clock = const SystemClock(), Random? random})
    : _clock = clock,
      _random = random ?? Random.secure();

  final Clock _clock;
  final Random _random;
  Uint8List _last = Uint8List(16);

  @override
  NodeId next() {
    final ms = _clock.now().millisecondsSinceEpoch;
    var bytes = Uint8List(16);
    for (var i = 0; i < 6; i++) {
      bytes[i] = (ms >> (8 * (5 - i))) & 0xff;
    }
    for (var i = 6; i < 16; i++) {
      bytes[i] = _random.nextInt(256);
    }
    bytes[6] = 0x70 | (bytes[6] & 0x0f); // version 7
    bytes[8] = 0x80 | (bytes[8] & 0x3f); // variant 10
    if (_compare(bytes, _last) <= 0) bytes = _increment(_last);
    _last = bytes;
    return NodeId.fromBytes(bytes);
  }

  static int _compare(Uint8List a, Uint8List b) {
    for (var i = 0; i < 16; i++) {
      if (a[i] != b[i]) return a[i] - b[i];
    }
    return 0;
  }

  /// One more in the random bits, carrying into the timestamp; the version and
  /// variant bits stay.
  static Uint8List _increment(Uint8List id) {
    final next = Uint8List.fromList(id);
    for (var i = 15; i >= 0; i--) {
      final free = switch (i) {
        6 => 0x0f,
        8 => 0x3f,
        _ => 0xff,
      };
      if (next[i] & free != free) {
        next[i] = (next[i] & ~free & 0xff) | ((next[i] & free) + 1);
        return next;
      }
      next[i] &= ~free & 0xff; // wrapped: zero the free bits and carry on
    }
    return next;
  }
}
