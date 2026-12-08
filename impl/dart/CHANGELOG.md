## 0.1.0-dev.1

- Folder tree: create, rename, move, soft delete, restore, hard delete, flags.
- Typed `ContainerInfo` and app properties (`setProperty` and friends).
- Content and versions: `write`, `setHead`, `revert`, `read`, `version`,
  `versions`. Content is stored once per SHA-256, in chunks of a size fixed
  per container (`chunkSize`, default 4 MiB).
- Operations that would change nothing change nothing.
- `setDeletable` and `setWritable` take a named `bool`; `setWritable` on a
  folder throws `NOT_A_FILE`. `move` takes `into:`.
- `isValidName` and `isValidMediaType` are exported.
- Opening checks the schema against the canonical one and runs
  `PRAGMA quick_check`; creating turns on incremental auto-vacuum.
- Fixed limits: nodes at most 255 levels deep (`NESTED_TOO_DEEP`), version
  strings at most 255 bytes (`VERSION_TOO_LONG`).
- Example app: Amqhora Browser (Flutter, Riverpod) with a bundled example
  container.
- Passes all conformance tests of the folder-tree and content slices.
