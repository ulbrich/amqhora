// A command-line example: prints what it does.
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:amqhora/amqhora.dart';

void main() {
  final path = '${Directory.systemTemp.path}${Platform.pathSeparator}example.amqhora';
  if (File(path).existsSync()) File(path).deleteSync();

  final container = createContainer(path, documentType: 'application/vnd.example.notes');
  try {
    final docs = container.createFolder('Docs');
    // the file and its first version in one step
    final readme = container.createFile(
      'readme.md',
      into: docs,
      content: utf8.encode('# Notes'),
      mediaType: 'text/markdown',
    );
    final first = container.node(readme).head!;
    // the media type stays that of the current version
    container.write(readme, utf8.encode('# Notes\n\nMore.'), author: 'Jane');
    container.setHead(readme, first); // go back; the next write starts a branch
    container.write(readme, utf8.encode('# Other notes'));

    for (final v in container.versions(readme)) {
      print('${v.label}: ${v.size} bytes'); // 1, 2, 1.1.1
    }
    print(utf8.decode(container.read(readme)!)); // # Other notes

    container.setDeletable(readme, deletable: false);
    try {
      container.trash.delete(docs);
    } on AmqhoraException catch (e) {
      print('Cannot delete Docs: ${e.code.value}'); // NOT_DELETABLE
    }
  } finally {
    container.close();
  }
}
