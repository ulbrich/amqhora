# Amqhora Browser

The example app of the [`amqhora`](../README.md) Dart package: a Flutter app
that opens an Amqhora container and shows what is inside. It never changes a
container.

- **Folder tree** with read-only (🔒) and protected (🛡) nodes, and files
  without content. The trash is hidden at start; the tree's menu shows it,
  struck through. The browser never unlocks a container, so a sealed name
  shows as *Sealed name* and sealed content as `LOCKED`.
- **Details** of a node: its path, its flags and its node properties
  (`title`, `purpose`, …).
- **Version tree** of every file: the line of versions, branches indented
  below the version they leave, the head marked.
- **Preview** of any version: pictures, text (Markdown, CSV, JSON, SVG source,
  …) and a hex dump for everything else, with size and SHA-256.
- **Container overview:** the format's metadata (`ContainerInfo`, including
  whether this SQLite enforces the value limits of rule R10), counts, and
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
libsodium. The app builds with the Flutter pinned in `.tool-versions` at the
repository root (`make setup` installs it).

## How it is built

The app uses [Riverpod](https://riverpod.dev) 3 for its state (`Notifier`,
`Provider`, `FutureProvider`; no code generation), widgets from
`package:material_ui` (Flutter 3.50 deprecates
`package:flutter/material.dart`) and `file_picker` for the system file
picker. It depends on the library by path (`path: ..`).

| File | Content |
|---|---|
| `lib/main.dart` | The app: `ProviderScope` and the light and dark themes |
| `lib/src/providers.dart` | All state; the diagram at its top shows how the providers depend on each other |
| `lib/src/container_source.dart` | Where a container comes from (bundled asset, file, picked content, URL) and how it is opened |
| `lib/src/ui/` | The screen: `browser_page.dart`, `tree_pane.dart`, `details_pane.dart`, `preview_view.dart`, and `format.dart` for sizes, times, icons and read errors |
| `lib/src/example_content.dart` | What the bundled container holds (pure Dart) |
| `tool/build_example_container.dart` | Writes `assets/example.amqhora` |
| `bin/amqhora_cli.dart` | A command-line example of the API: `dart run bin/amqhora_cli.dart` |

State flows one way. `sourceProvider` says which container to open, and
`openedContainerProvider` opens it, closing the previous one, and also one
whose opening was given up because the source changed meanwhile. Opening the
same source again invalidates `openedContainerProvider` with `asReload:
true`: Riverpod 3 would otherwise keep the closed container, or the last
error, as its state while the source opens again. For the same reason the
panes show an error only while they are not loading again. Everything the
UI shows is computed from the open container plus the user's choices: which
folders are expanded, which node and version are selected, and whether the
trash is shown.

The container runs on an `AmqhoraIsolate`, so the file, hashing and
decompression never block the UI. Each derived provider is a
`FutureProvider` that makes one call to that isolate, which reads everything
it needs in one read transaction; the preview reads the version, then
streams its content with `openRead`. A read that fails (a damaged, locked or
closed container, any `AmqhoraFailure`) is shown where its result would
be, and is not retried. A read-only open does not check the schema's CHECK
constraints, so a file with a damaged value opens, and every read that
touches the value shows `CORRUPT`. A path through a sealed name cannot be
read while locked; the details say so instead of failing. A preview reads at most the first 64 KiB
of text or binary content; pictures over 32 MiB are not read. Widget tests
replace `openerProvider` with an in-memory container behind
`AmqhoraIsolate.inline`, which checks that what goes to the isolate could
be sent there.

Every container is opened read-only. SQLite needs a file, so the bundled
asset, downloads and picked files without a path (each at most 512 MiB)
are copied to a temporary folder that is deleted when the container is
closed. Picked files with a path are opened in place. Files from elsewhere are opened without
`requireLimits`, as the SQLite that `package:sqlite3` bundles cannot bound
values; the overview says so.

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
make example-analyze        # flutter analyze --fatal-infos
```

The widget tests (`test/browser_test.dart`) run the app on the example
container in memory: overview, version tree, a folder's node properties,
previews, showing and hiding the trash, the narrow layout, the URL dialog,
the error screen for a file that is not a container, a read that fails (also
under "expand all"), sealed names and content of a locked container, and
opening the same source again, also after a failed open or read.
`test/providers_test.dart` covers the providers with a container on its own
isolate, an open given up because the source changed, and the temporary copy
deleted also when closing fails.
