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
    final readme = container.createFile('readme.md', parent: docs);

    final first = container.write(readme, utf8.encode('# Notes'), mediaType: 'text/markdown');
    container.write(readme, utf8.encode('# Notes\n\nMore.'), mediaType: 'text/markdown', createdBy: 'Jane');
    container.setHead(readme, to: first); // go back; the next write starts a branch
    container.write(readme, utf8.encode('# Other notes'), mediaType: 'text/markdown');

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
