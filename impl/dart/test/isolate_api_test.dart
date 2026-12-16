// AmqhoraIsolate mirrors the API of AmqhoraContainer and its groups by hand:
// this test fails when an operation is added there and not here. It runs on
// the VM only, where dart:mirrors still works.
// ignore_for_file: deprecated_member_use
import 'dart:mirrors';

import 'package:amqhora/amqhora.dart';
import 'package:test/test.dart';

/// The public instance members of [type] by name: `get x` for a getter,
/// `x()` for a method.
Set<String> members(Type type) {
  final c = reflectClass(type);
  return {
    for (final MapEntry(:key, :value) in c.instanceMembers.entries)
      if (!value.isPrivate && value.owner == c && !value.isSetter && !value.isOperator)
        value.isGetter ? 'get ${MirrorSystem.getName(key)}' : '${MirrorSystem.getName(key)}()',
  };
}

/// The name of [member] as [members] gives it.
String plain(String member) => member.startsWith('get ') ? member.substring(4) : member.replaceAll('()', '');

/// [m]'s parameters: name, named, optional, type.
List<(String, bool, bool, String)> parametersOf(MethodMirror m) => [
  for (final p in m.parameters) (MirrorSystem.getName(p.simpleName), p.isNamed, p.isOptional, typeName(p.type)),
];

/// [t] as Dart writes it, e.g. `Stream<List<int>>`, but without `?`:
/// mirrors drop it from a type, though not from its type arguments.
String typeName(TypeMirror t) =>
    (t.hasReflectedType ? '${t.reflectedType}' : MirrorSystem.getName(t.simpleName)).replaceAll('?', '');

/// [m]'s return type ([MethodMirror.returnType] of a getter too).
String returnOf(MethodMirror m) => typeName(m.returnType);

/// Members the facade leaves out on purpose, with the reason.
const notMirrored = {
  AmqhoraContainer: {
    'readTransaction()': 'a transaction cannot span isolates: run one there with run(…)',
    'openReader()': 'a reader holds its place on the container\'s isolate: openRead streams the same parts',
  },
};

/// Members only the facade has.
const facadeOnly = {
  AmqhoraIsolate: {'run()'},
};

/// Members the facade returns as they are, not as a `Future`.
const sameReturn = {
  AmqhoraContainer: {'get info': 'read once when the container opens; it never changes'},
};

/// Members whose parameters differ on purpose.
const otherParameters = {
  AmqhoraContainer: {'merge()': 'takes a function that opens the other copy on the container\'s isolate'},
};

/// The parameters of [member] of [type]: name, named, optional, type.
List<(String, bool, bool, String)> parameters(Type type, String member) =>
    parametersOf(reflectClass(type).instanceMembers[Symbol(plain(member))]!);

/// The return type of [member] of [type].
String returns(Type type, String member) => returnOf(reflectClass(type).instanceMembers[Symbol(plain(member))]!);

/// What the facade returns for a member of the container that returns
/// [t]: a `Future` of the same, a stream as it is, a group as the facade's
/// group.
String facadeReturn(String t, Map<String, String> groups) {
  if (groups[t] case final g?) return g;
  if (t.startsWith('Stream<') || t.startsWith('Future<')) return t;
  if (t.startsWith('FutureOr<')) return 'Future<${t.substring(9)}';
  return 'Future<$t>';
}

/// A top-level function of the package.
MethodMirror function(String library, String name) =>
    currentMirrorSystem().libraries[Uri.parse('package:amqhora/src/$library')]!.declarations[Symbol(name)]!
        as MethodMirror;

void main() {
  for (final (facade, top) in [('open', 'openContainer'), ('create', 'createContainer')]) {
    test('AmqhoraIsolate.$facade takes the parameters of $top', () {
      final m = reflectClass(AmqhoraIsolate).staticMembers[Symbol(facade)]!;
      expect(parametersOf(m), parametersOf(function('files.dart', top)));
    });
  }

  final pairs = <(Type, Type)>[
    (AmqhoraContainer, AmqhoraIsolate),
    (AmqhoraTrash, AmqhoraIsolateTrash),
    (AmqhoraProperties, AmqhoraIsolateProperties),
    (AmqhoraNodeProperties, AmqhoraIsolateNodeProperties),
    (AmqhoraExtensions, AmqhoraIsolateExtensions),
    (AmqhoraSearch, AmqhoraIsolateSearch),
    (AmqhoraPreviews, AmqhoraIsolatePreviews),
    (AmqhoraEncryption, AmqhoraIsolateEncryption),
    (AmqhoraSignatures, AmqhoraIsolateSignatures),
    (AmqhoraMaintenance, AmqhoraIsolateMaintenance),
    (AmqhoraExchange, AmqhoraIsolateExchange),
  ];

  for (final (container, facade) in pairs) {
    test('$facade has every operation of $container', () {
      final skipped = notMirrored[container]?.keys.toSet() ?? const <String>{};
      expect(members(container).difference(skipped), members(facade).difference(facadeOnly[facade] ?? const {}));
    });

    test('$facade takes the parameters of $container, with the same types', () {
      final differ = otherParameters[container]?.keys.toSet() ?? const <String>{};
      for (final name in members(container).intersection(members(facade)).difference(differ)) {
        expect(parameters(facade, name), parameters(container, name), reason: name);
      }
    });

    test('$facade returns what $container returns, as a Future', () {
      final groups = {for (final (c, f) in pairs) '$c': '$f'};
      final same = sameReturn[container]?.keys.toSet() ?? const <String>{};
      for (final name in members(container).intersection(members(facade))) {
        final expected = returns(container, name);
        expect(returns(facade, name), same.contains(name) ? expected : facadeReturn(expected, groups), reason: name);
      }
    });
  }
}
