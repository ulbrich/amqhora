// The folder tree: reading it, creating nodes, renaming, moving, the trash
// of nodes and the flags. Each operation runs its checks in the order of
// SPECIFICATION 3.3 before its first write; the caller holds a transaction.

import { type Core, type NodeKind, type NodeRow, nodeSelect, storedText } from "./core.ts";
import { ensure, fail } from "./errors.ts";
import { Id } from "./id.ts";
import { compareUtf8, isValidName, maxDepth, utf8Length } from "./validation.ts";

/** The default of a new file's keepCopies: three previous versions per branch. */
export const defaultKeepCopies = 3;

export function checkName(name: string): void {
  if (!isValidName(name))
    fail("INVALID_NAME", `invalid name (${typeof name === "string" ? utf8Length(name) : 0} bytes)`);
}

/** A checked create_folder or create_file without content. */
export interface CreatePlan {
  id: Id;
  parent: Id;
  kind: NodeKind;
  name: string;
  sealed: boolean;
  now: number;
}

/** The checks of create_folder and create_file with the new node's ID (SPECIFICATION 3.3). */
export function checkCreate(
  c: Core,
  id: Id,
  kind: NodeKind,
  parent: Id,
  name: string,
  sealed: boolean,
  now: number,
): CreatePlan {
  c.checkNewId(id); // ID_TAKEN, HARD_DELETED
  checkName(name); // INVALID_NAME
  const folder = c.existing(parent); // NOT_FOUND
  ensure(folder.kind !== "file", "NOT_A_FOLDER", `node ${parent} is a file`);
  ensure(!c.inTrash(parent), "IN_TRASH", "the parent is in the trash");
  c.keyForName(sealed, parent, sealed, id); // NOT_ENCRYPTED, LOCKED
  ensure(!c.nameTaken(parent, name, c.nameMac(name), id), "NAME_TAKEN", `the name exists in ${parent}`);
  c.checkDepth(parent, null); // NESTED_TOO_DEEP
  return { id, parent, kind, name, sealed, now };
}

export function applyCreate(c: Core, p: CreatePlan): void {
  const [value, mac] = c.storedName(p.id, p.name, p.sealed);
  const keep = p.kind === "file" ? defaultKeepCopies : 0; // the schema requires 0 for folders
  c.db.run(
    "INSERT INTO nodes (id, parent_id, type, name, name_mac, keep_copies, created_at, updated_at, changed_at) " +
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    p.id.raw,
    p.parent.raw,
    p.kind,
    value,
    mac,
    keep,
    p.now,
    p.now,
    p.now,
  );
}

/** create_folder, or create_file without content. */
export function create(c: Core, kind: NodeKind, parent: Id, name: string, sealed: boolean): Id {
  return c.change((now) => {
    const id = c.ids.nextId();
    applyCreate(c, checkCreate(c, id, kind, parent, name, sealed, now));
    return id;
  });
}

/** A checked rename, move_as or restore with a new name. */
interface RenamePlan {
  node: NodeRow;
  into: Id;
  name: string;
  /** Columns set besides the name and changed_at, e.g. "parent_id = ?, ". */
  columns: string;
  params: (Uint8Array | null)[];
  now: number;
}

/** Stores a new name, sealed with a new nonce if the node's is sealed, with the plan's other columns. */
function applyRename(c: Core, p: RenamePlan): void {
  const [value, mac] = c.storedName(p.node.id, p.name, p.node.nameSealed);
  c.modify(p.node.id, p.columns + "name = ?, name_mac = ?, changed_at = ?", ...p.params, value, mac, p.now);
}

export function rename(c: Core, id: Id, name: string): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root has no name");
    checkName(name); // INVALID_NAME
    const parent = n.parent!;
    // a sealed name is sealed again
    if (n.nameSealed || n.deletedAt === null) c.keyForName(n.nameSealed, parent, n.nameSealed, id);
    if (n.deletedAt === null) {
      ensure(!c.nameTaken(parent, name, c.nameMac(name), id), "NAME_TAKEN", `the name exists in ${parent}`);
    }
    if (n.name === name) return;
    applyRename(c, { node: n, into: parent, name, columns: "", params: [], now });
  });
}

export function move(c: Core, id: Id, into: Id): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root cannot be moved");
    const folder = c.existing(into); // NOT_FOUND
    ensure(folder.kind !== "file", "NOT_A_FOLDER", `node ${into} is a file`);
    ensure(!c.isAncestorOrSelf(id, into), "CYCLE", "a folder cannot move into itself");
    ensure(!c.inTrash(into), "IN_TRASH", "the target folder is in the trash");
    if (n.deletedAt === null) {
      c.keyForName(false, into, n.nameSealed, id); // NOT_ENCRYPTED, LOCKED
      const [plain, mac] = c.ownName(n);
      ensure(!c.nameTaken(into, plain, mac, id), "NAME_TAKEN", `the name of ${id} exists in ${into}`);
    }
    c.checkDepth(into, id); // NESTED_TOO_DEEP
    if (n.parent!.equals(into)) return;
    c.modify(id, "parent_id = ?, changed_at = ?", into.raw, now);
  });
}

export function moveAs(c: Core, id: Id, into: Id, name: string): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root cannot be moved");
    const folder = c.existing(into); // NOT_FOUND
    ensure(folder.kind !== "file", "NOT_A_FOLDER", `node ${into} is a file`);
    checkName(name); // INVALID_NAME
    ensure(!c.isAncestorOrSelf(id, into), "CYCLE", "a folder cannot move into itself");
    const stays = n.parent!.equals(into);
    if (!stays) ensure(!c.inTrash(into), "IN_TRASH", "the target folder is in the trash");
    // a sealed name is sealed again
    if (n.nameSealed || n.deletedAt === null) c.keyForName(n.nameSealed, into, n.nameSealed, id);
    if (n.deletedAt === null) {
      ensure(!c.nameTaken(into, name, c.nameMac(name), id), "NAME_TAKEN", `the name exists in ${into}`);
    }
    c.checkDepth(into, id); // NESTED_TOO_DEEP
    if (n.name === name && stays) return;
    if (n.name === name) {
      // the same name keeps its stored form: a sealed one is not sealed anew
      c.modify(id, "parent_id = ?, changed_at = ?", into.raw, now);
      return;
    }
    // the trigger nodes_parent_update runs whenever parent_id is set, also to
    // the same folder, and refuses one in the trash: set it only to move
    applyRename(c, {
      node: n,
      into,
      name,
      columns: stays ? "" : "parent_id = ?, ",
      params: stays ? [] : [into.raw],
      now,
    });
  });
}

export function softDelete(c: Core, id: Id): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root cannot be deleted");
    ensure(n.deletedAt === null, "IN_TRASH", "already in the trash");
    ensure(!c.subtreeHasNonDeletable(id), "NOT_DELETABLE", "the node or something inside it is not deletable");
    c.modify(id, "deleted_at = ?, changed_at = ?", now, now);
  });
}

/** restore, under the old name or (newName) a new one. */
export function restore(c: Core, id: Id, newName: string | null): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root is never in the trash");
    ensure(n.deletedAt !== null, "NOT_IN_TRASH", "not soft-deleted");
    if (newName !== null) checkName(newName); // INVALID_NAME
    const parent = n.parent!;
    // a new name of a sealed node is sealed
    c.keyForName(newName !== null && n.nameSealed, parent, n.nameSealed, id); // NOT_ENCRYPTED, LOCKED
    const [plain, mac] = newName === null ? c.ownName(n) : [newName, c.nameMac(newName)];
    ensure(!c.nameTaken(parent, plain, mac, id), "NAME_TAKEN", `the name exists in ${parent}`);
    if (newName === null) {
      c.modify(id, "deleted_at = NULL, changed_at = ?", now);
      return;
    }
    applyRename(c, { node: n, into: parent, name: newName, columns: "deleted_at = NULL, ", params: [], now });
  });
}

export function purge(c: Core, id: Id): void {
  c.change(() => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root cannot be deleted");
    ensure(!c.subtreeHasNonDeletable(id), "NOT_DELETABLE", "the node or something inside it is not deletable");
    c.db.run("DELETE FROM nodes WHERE id = ?", id.raw);
  });
}

export function setDeletable(c: Core, id: Id, deletable: boolean): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root has no flags");
    if (n.isDeletable === deletable) return;
    c.modify(id, "is_deletable = ?, changed_at = ?", deletable, now);
  });
}

export function setWritable(c: Core, id: Id, writable: boolean): void {
  c.change((now) => {
    const n = c.existing(id); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root has no flags");
    ensure(n.kind === "file", "NOT_A_FILE", `node ${id} is not a file`);
    if (n.isWritable === writable) return;
    c.modify(id, "is_writable = ?, changed_at = ?", writable, now);
  });
}

// ---------------------------------------------------------------------------
// Reading the tree

/** The nodes directly inside `parent`, sorted by name (byte order) and ID. */
export function children(c: Core, parent: Id, includeDeleted: boolean): NodeRow[] {
  return c.view(() => {
    c.existing(parent);
    const found = c.nodes(
      nodeSelect + " WHERE parent_id = ?" + (includeDeleted ? "" : " AND deleted_at IS NULL"),
      parent.raw,
    );
    return found.sort((a, b) => compareUtf8(a.name, b.name) || a.id.compare(b.id));
  });
}

/** The node at a "/"-separated path from the root, outside the trash; empty parts are skipped. */
export function nodeAt(c: Core, path: string): NodeRow {
  return c.view(() => {
    let current = c.existing(Id.root);
    for (const name of path.split("/")) {
      if (name === "") continue;
      const found = c.nodes(
        nodeSelect +
          " WHERE parent_id = ? AND deleted_at IS NULL AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
        current.id.raw,
        name,
        c.nameMac(name),
      );
      if (found.length === 0) {
        if (
          c.key === null &&
          c.db.flag(
            "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND typeof(name) = 'blob')",
            current.id.raw,
          )
        ) {
          fail("LOCKED", "the container is locked");
        }
        fail("NOT_FOUND", `no node of that name in ${current.id}`);
      }
      current = found[0]!;
    }
    return current;
  });
}

/** The "/"-separated path of a node from the root; empty for the root. */
export function pathOf(c: Core, id: Id): string {
  return c.view(() => {
    const names: string[] = [];
    for (let n = c.existing(id); n.kind !== "root"; n = c.existing(n.parent!)) {
      // a chain of parents longer than the deepest a node may be is damage, also one that loops
      if (names.length >= maxDepth || n.parent === null)
        fail("CORRUPT", `node ${id} is more than ${maxDepth} levels deep`);
      if (n.nameSealed && c.key === null) fail("LOCKED", "the path has a sealed name");
      names.push(n.name);
    }
    return names.reverse().join("/");
  });
}

/** A node's role, what it means to the app; null if it has none. CORRUPT for one that is not UTF-8 text. */
export function role(c: Core, id: Id): string | null {
  return c.view(() => {
    c.existing(id);
    const row = c.db.get("SELECT typeof(role) AS t, CAST(role AS BLOB) AS role FROM nodes WHERE id = ?", id.raw)!;
    if (row.t === "null") return null;
    if (row.t !== "text") fail("CORRUPT", `the role of ${id} is not text`);
    return storedText(row.role ?? new Uint8Array());
  });
}
