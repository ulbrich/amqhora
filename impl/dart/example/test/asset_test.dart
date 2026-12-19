import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'example_container.dart';

void main() {
  test('the bundled asset is what tool/build_example_container.dart writes', () {
    final asset = openContainer('assets/example.amqhora', readOnly: true);
    final fresh = buildExampleInMemory();
    try {
      expect(
        dumpForTesting(asset),
        dumpForTesting(fresh),
        reason: 'Run "dart run tool/build_example_container.dart" after changing example_content.dart',
      );
      expect(asset.info.containerId, fresh.info.containerId);
      expect(asset.properties.all, fresh.properties.all);
    } finally {
      asset.close();
      fresh.close();
    }
  });
}
