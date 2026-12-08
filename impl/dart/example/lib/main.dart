/// Amqhora Browser: the example app of the `amqhora` package.
///
/// Opens an Amqhora container (the bundled example, a file, or a URL) and
/// shows its folder tree, the version history of every file, previews of the
/// content, and the container's metadata. It never changes a container.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'src/ui/browser_page.dart';

void main() => runApp(const ProviderScope(child: AmqhoraBrowserApp()));

class AmqhoraBrowserApp extends StatelessWidget {
  const AmqhoraBrowserApp({super.key});

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness brightness) =>
        ThemeData(colorSchemeSeed: const Color(0xFF3F6FD8), brightness: brightness);
    return MaterialApp(
      title: 'Amqhora Browser',
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      debugShowCheckedModeBanner: false,
      home: const BrowserPage(),
    );
  }
}
