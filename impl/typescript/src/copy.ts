// Copies (SPECIFICATION 2.12): a file, or a folder with what is inside it,
// copied into a folder as new nodes without history.

import { type Core, type NodeRow } from "./core.ts";
import { ensure, fail } from "./errors.ts";
import type { Id } from "./id.ts";
import { insertPreview, type Preview, previewImage, previewRows } from "./previews.ts";
import { checkName } from "./tree.ts";
import { maxDepth } from "./validation.ts";

/** One node of a copy with its new ID and, for a file with content, its new version's ID. */
interface Copied {
  node: NodeRow;
  id: Id;
  version: Id | null;
  /** With their images opened. */
  previews: Preview[];
}

/** What a copy of id copies: the node and everything below it not soft-deleted, a folder before its children, by ID. */
function copyPlan(c: Core, id: Id): NodeRow[] {
  // a walk without recursion, as in Rust: an untrusted tree may be deep or loop (CORRUPT)
  const plan: NodeRow[] = [];
  const seen = new Set<string>();
  const todo: Id[] = [id];
  for (let next = todo.pop(); next !== undefined; next = todo.pop()) {
    if (seen.has(next.hex)) fail("CORRUPT", `node ${next} is inside itself`);
    seen.add(next.hex);
    plan.push(c.existing(next));
    const children = c.selectIds(
      "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id",
      next.raw,
    );
    // the first child on top: the plan lists children by ID
    for (let i = children.length - 1; i >= 0; i--) todo.push(children[i]!);
  }
  return plan;
}

/** ID_TAKEN if a new ID is in use or two are the same, HARD_DELETED if one belonged to a purged node or version. */
function checkFresh(c: Core, fresh: Id[]): void {
  const seen = new Set<string>();
  for (const id of fresh) {
    ensure(!seen.has(id.hex), "ID_TAKEN", `ID ${id} is used twice`);
    seen.add(id.hex);
  }
  for (const id of fresh) {
    ensure(
      !c.db.flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) " +
          "OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)",
        id.raw,
      ),
      "ID_TAKEN",
      `ID ${id} is in use`,
    );
  }
  for (const id of fresh) {
    ensure(
      !c.db.flag("SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", id.raw),
      "HARD_DELETED",
      `ID ${id} belonged to a purged node or version`,
    );
  }
}

/** How many levels a plan has below its first node: only what is copied counts. */
function planHeight(plan: Copied[]): number {
  const level = new Map<string, number>([[plan[0]!.node.id.hex, 0]]);
  let h = 0;
  for (const e of plan.slice(1)) {
    const l = level.get(e.node.parent!.hex)! + 1;
    level.set(e.node.id.hex, l);
    h = Math.max(h, l);
  }
  return h;
}

/** The checks of copy, with the new IDs drawn once the nodes are known. Order: SPECIFICATION 3.3. */
function checkCopy(c: Core, id: Id, into: Id, name: string | null): Copied[] {
  const n = c.existing(id); // NOT_FOUND
  ensure(n.kind !== "root", "IS_ROOT", "the root cannot be copied");
  const p = c.existing(into); // NOT_FOUND
  ensure(p.kind !== "file", "NOT_A_FOLDER", `node ${into} is a file`);
  // the order of the specification: a node, then its new version's ID
  const plan: Copied[] = [];
  const fresh: Id[] = [];
  for (const m of copyPlan(c, id)) {
    const e: Copied = { node: m, id: c.ids.nextId(), version: null, previews: [] };
    fresh.push(e.id);
    if (m.head !== null) {
      e.version = c.ids.nextId();
      fresh.push(e.version);
    }
    plan.push(e);
  }
  checkFresh(c, fresh); // ID_TAKEN, HARD_DELETED
  if (name !== null) checkName(name); // INVALID_NAME
  for (const t of [id, into]) ensure(!c.inTrash(t), "IN_TRASH", "the node or the folder is in the trash");
  const top = plan[0]!.id;
  const needsKey = plan.some(
    (e) =>
      e.node.nameSealed ||
      c.db.flag("SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)", e.node.id.raw),
  );
  if (needsKey) c.requireKey(); // NOT_ENCRYPTED, LOCKED
  c.keyForName(false, into, n.nameSealed, top); // NOT_ENCRYPTED, LOCKED
  const [plain, mac] = name === null ? c.ownName(n) : [name, c.nameMac(name)];
  ensure(!c.nameTaken(into, plain, mac, top), "NAME_TAKEN", `the name exists in ${into}`);
  ensure(
    c.depth(into) + 1 + planHeight(plan) <= maxDepth,
    "NESTED_TOO_DEEP",
    `the copy would be more than ${maxDepth} levels deep`,
  );
  // what the writes copy: the previews, opened (CORRUPT if one does not)
  for (const e of plan) e.previews = previewRows(c, e.node.id).map((q) => ({ ...q, image: previewImage(c, q) }));
  return plan;
}

/** Writes the copy of one node into parent as name: its row, new version, flags, app properties and previews. */
function copyNode(c: Core, e: Copied, parent: Id, name: string, now: number): void {
  const m = e.node;
  const [value, mac] = c.storedName(e.id, name, m.nameSealed);
  c.db.run(
    "INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, updated_at, changed_at) " +
      "SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?",
    e.id.raw,
    parent.raw,
    value,
    mac,
    now,
    now,
    now,
    m.id.raw,
  );
  if (e.version !== null) {
    c.db.run(
      "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) " +
        "SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
      e.version.raw,
      e.id.raw,
      now,
      m.head!.raw,
    );
    c.db.run("UPDATE nodes SET head_version_id = ? WHERE id = ?", e.version.raw, e.id.raw);
  }
  // after the version: a read-only file takes none
  if (!m.isWritable) c.db.run("UPDATE nodes SET is_writable = 0 WHERE id = ?", e.id.raw);
  c.db.run(
    "INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?",
    e.id.raw,
    m.id.raw,
  );
  for (const q of e.previews) insertPreview(c, e.id, q.maxPx, q.mediaType, q.image, q.sealed, now);
}

/** copy: returns the ID of the copy of id. */
export function copy(c: Core, id: Id, into: Id, name: string | null): Id {
  return c.change((now) => {
    const plan = checkCopy(c, id, into, name);
    const newIds = new Map(plan.map((e) => [e.node.id.hex, e.id]));
    for (const e of plan) {
      let parent = e.node.parent === null ? undefined : newIds.get(e.node.parent.hex);
      let newName = e.node.name;
      if (e.node.id.equals(id)) {
        parent = into;
        if (name !== null) newName = name;
      }
      if (parent === undefined) fail("CORRUPT", "a copied node has no parent");
      copyNode(c, e, parent, newName, now);
    }
    return plan[0]!.id;
  });
}
