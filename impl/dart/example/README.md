# Amqhora Browser

The example app of the [`amqhora`](../README.md) Dart package: a Flutter app
that opens an Amqhora container and shows what is inside. It never changes a
container.

- **Folder tree** with read-only (🔒) and protected (🛡) nodes, and files
  without content. The trash is hidden at start; the tree's menu shows it,
  struck through.
- **Version tree** of every file: the line of versions, branches indented
  below the version they leave, the head marked.
- **Preview** of any version: pictures, text (Markdown, CSV, JSON, SVG source,
  …) and a hex dump for everything else, with size and SHA-256.
- **Container overview:** the format's metadata (`ContainerInfo`), counts, and
  the app properties.
- **Open from anywhere:** the bundled example at start, any file through the
  system file picker (which also reaches iCloud, Google Drive and other
  providers), or a URL.
- Tree and details side by side on wide screens; on phones the details open
  on top of the tree (a long press opens a folder's details).

```sh
flutter run                 # from this folder: macOS, Windows, Linux, iOS or Android
```

The web is not supported: the library needs `dart:io`, a native SQLite and
libsodium.

## How it is built

| File | Content |
|---|---|
| `lib/main.dart` | The app: `ProviderScope` and the theme |
| `lib/src/providers.dart` | All state, with [Riverpod](https://riverpod.dev); the diagram at its top shows how the providers depend on each other |
| `lib/src/container_source.dart` | Where a container comes from (bundled asset, file, picked bytes, URL) and how it is opened |
| `lib/src/ui/` | The screen: `browser_page.dart`, `tree_pane.dart`, `details_pane.dart`, `preview_view.dart` |
| `lib/src/example_content.dart` | What the bundled container holds (pure Dart) |
| `tool/build_example_container.dart` | Writes `assets/example.amqhora` |
| `bin/amqhora_cli.dart` | A command-line example of the API: `dart run bin/amqhora_cli.dart` |

State flows one way. `sourceProvider` says which container to open, and
`openedContainerProvider` opens it, closing the previous one. Everything the
UI shows is computed from the open container plus the user's choices: which
folders are expanded, which node and version are selected, and whether the
trash is shown. The library's API is synchronous, so those are plain
`Provider`s.

SQLite needs a file, so the bundled asset and downloads are copied to a
temporary folder that is deleted when the container is closed. Picked files
are opened in place.

## The bundled container

`assets/example.amqhora` is built by `lib/src/example_content.dart` with a
fixed clock and fixed IDs, so the same code always writes the same bytes. It
holds folders three levels deep, a file with branched versions and a revert,
a picture that changed from SVG to PNG, a read-only file, a protected file, an
empty file, a soft-deleted folder and file, and three app properties.

After changing `example_content.dart`, rebuild the asset:

```sh
make example-container      # from the repository root
```

`test/asset_test.dart` fails if the asset and `example_content.dart` disagree.

## Tests

```sh
make example-test           # from the repository root
```

The widget tests run the app on the example container in memory: overview,
version tree, previews, showing and hiding the trash, the narrow layout, the
URL dialog, and the error screen for a file that is not a container.
