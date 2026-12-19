// The trash of versions, pruning, emptying the trash and unused content.

import { Budgets, SkipWalk } from "./chains.ts";
import { type Core, hex, unhex } from "./core.ts";
import { ensure, invalidArgument } from "./errors.ts";
import type { Id } from "./id.ts";

/** soft_delete_version: one version of a file to the trash. */
export function deleteVersion(c: Core, file: Id, version: Id): void {
  c.change((now) => {
    const n = c.file(file); // NOT_FOUND, NOT_A_FILE
    const v = c.versionOf(n, version); // NOT_FOUND
    ensure(v.deletedAt === null, "IN_TRASH", `version ${version} is in the trash already`);
    c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
    ensure(n.head === null || !n.head.equals(version), "IS_HEAD", `version ${version} is the current one`);
    c.db.run("UPDATE versions SET deleted_at = ? WHERE id = ?", now, version.raw);
  });
}

/** restore_version: one version of a file out of the trash. */
export function restoreVersion(c: Core, file: Id, version: Id): void {
  c.change(() => {
    const n = c.file(file); // NOT_FOUND, NOT_A_FILE
    const v = c.versionOf(n, version); // NOT_FOUND
    ensure(v.deletedAt !== null, "NOT_IN_TRASH", `version ${version} is not in the trash`);
    c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
    c.db.run("UPDATE versions SET deleted_at = NULL WHERE id = ?", version.raw);
  });
}

/** set_keep_copies: how many previous versions per branch a file keeps (null: all), pruning at once. */
export function setKeepCopies(c: Core, file: Id, copies: number | bigint | null): void {
  if (
    copies !== null &&
    !(typeof copies === "number" && Number.isSafeInteger(copies) && copies >= 0) &&
    !(typeof copies === "bigint" && copies >= 0n && copies <= 0x7fffffffffffffffn)
  ) {
    invalidArgument(`keep copies ${String(copies)} is not a number of copies`);
  }
  c.change((now) => keepCopiesIn(c, file, copies, now));
}

/** set_keep_copies with a checked value, inside the caller's transaction. */
export function keepCopiesIn(c: Core, file: Id, copies: number | bigint | null, now: number): void {
  const n = c.existing(file); // NOT_FOUND
  ensure(n.kind !== "root", "IS_ROOT", "the root has no versions");
  ensure(n.kind === "file", "NOT_A_FILE", `node ${file} is not a file`);
  c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
  if (n.keepCopies === null ? copies === null : copies !== null && BigInt(n.keepCopies) === BigInt(copies)) return;
  c.modify(file, "keep_copies = ?, changed_at = ?", copies, now);
  prune(c, file);
}

/** Throws InvalidArgumentError unless copies is a number of copies (or null for all). */
export function checkKeepCopies(copies: number | bigint | null): void {
  if (
    copies !== null &&
    !(typeof copies === "number" && Number.isSafeInteger(copies) && copies >= 0) &&
    !(typeof copies === "bigint" && copies >= 0n && copies <= 0x7fffffffffffffffn)
  ) {
    invalidArgument(`keep copies ${String(copies)} is not a number of copies`);
  }
}

/**
 * empty_trash: deletes for good everything in the trash that can be: every
 * soft-deleted node with everything inside it (unless something inside was
 * made non-deletable), then every soft-deleted version of a writable file
 * outside the trash.
 */
export function emptyTrash(c: Core): void {
  c.change(() => {
    for (const id of c.selectIds("SELECT id FROM nodes WHERE deleted_at IS NOT NULL")) {
      if (c.subtreeHasNonDeletable(id)) continue;
      // ON DELETE CASCADE removes the subtree; a node inside that was deleted already is gone
      c.db.run("DELETE FROM nodes WHERE id = ?", id.raw);
    }
    const files = c.selectIds(
      "SELECT DISTINCT v.node_id FROM versions v JOIN nodes n ON n.id = v.node_id " +
        "WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1",
    );
    for (const file of files) {
      if (c.inTrash(file)) continue;
      const gone = c.db
        .all("SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL", file.raw)
        .map((r) => hex(r.id as Uint8Array));
      removeVersions(c, file, gone);
    }
  });
}

/** gc_blobs: deletes the content no version uses any more, also no version in the trash. */
export function collectGarbage(c: Core): void {
  c.change(() => {
    c.db.run("DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)");
  });
}

interface Link {
  parent: string | null;
  deleted: boolean;
}

/** The parent and trash state of every version of the file, by ID in hex. */
function links(c: Core, file: Id): Map<string, Link> {
  const out = new Map<string, Link>();
  for (const r of c.db.all(
    "SELECT id, parent_id, deleted_at IS NOT NULL AS deleted FROM versions WHERE node_id = ?",
    file.raw,
  )) {
    out.set(hex(r.id as Uint8Array), {
      parent: r.parent_id === null ? null : hex(r.parent_id as Uint8Array),
      deleted: r.deleted === 1,
    });
  }
  return out;
}

/**
 * The versions pruning keeps, but the signed ones: the current version and
 * the branch tips, each with up to `keep` versions above it that are not in
 * the trash.
 */
export function keptVersions(all: Map<string, Link>, keep: number, head: string | null): Set<string> {
  const skipDeleted = new SkipWalk(
    (id) => all.get(id)?.parent ?? null,
    (id) => all.get(id)?.deleted === true,
    all.size,
  );
  const liveAbove = (p: string | null): string | null => {
    // a missing version, or a cycle in the trash, ends the walk
    const end = skipDeleted.end(p);
    if (end === null) return null;
    const l = all.get(end);
    return l === undefined || l.deleted ? null : end;
  };
  const up = new Map<string, string | null>();
  // a version is a tip unless it is the next live version above another live one
  const notTip = new Set<string>();
  for (const [id, l] of all) {
    if (l.deleted) continue;
    const above = liveAbove(l.parent);
    up.set(id, above);
    if (above !== null) notTip.add(above);
  }
  const kept = new Set<string>();
  const b = new Budgets();
  // no walk is longer than the versions there are, whatever keep says
  const steps = Math.min(keep, all.size);
  for (const [id, l] of all) {
    if (l.deleted || (notTip.has(id) && head !== id)) continue;
    kept.add(id);
    b.walk(
      up.get(id) ?? null,
      steps,
      (x) => up.get(x) ?? null,
      (x) => kept.add(x),
    );
  }
  return kept;
}

/** The new parent of each version that stays and whose parent goes: the nearest version above that stays. */
function newParents(all: Map<string, Link>, removed: Set<string>): Map<string, string | null> {
  const surviving = new SkipWalk(
    (id) => all.get(id)?.parent ?? null,
    (id) => removed.has(id),
    all.size,
  );
  const out = new Map<string, string | null>();
  for (const [id, l] of all) {
    if (!removed.has(id) && l.parent !== null && removed.has(l.parent)) out.set(id, surviving.end(l.parent));
  }
  return out;
}

/**
 * Removes the versions of the file its keepCopies no longer keeps: all but
 * the current version, the branch tips and the signed versions, the current
 * version and the tips each with up to keepCopies versions above it.
 * Versions in the trash neither count nor go.
 */
export function prune(c: Core, file: Id): void {
  const row = c.db.getBig("SELECT keep_copies, head_version_id FROM nodes WHERE id = ?", file.raw)!;
  if (row.keep_copies === null) return;
  const head = row.head_version_id === null ? null : hex(row.head_version_id as Uint8Array);
  const all = links(c, file);
  const keep = row.keep_copies as bigint;
  const kept = keptVersions(all, keep > 0n ? Number(keep > BigInt(all.size) ? BigInt(all.size) : keep) : 0, head);
  for (const r of c.db.all(
    "SELECT DISTINCT s.version_id FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ?",
    file.raw,
  )) {
    kept.add(hex(r.version_id as Uint8Array));
  }
  const gone: string[] = [];
  for (const [id, l] of all) if (!l.deleted && !kept.has(id)) gone.push(id);
  removeVersions(c, file, gone);
}

/**
 * Deletes versions of the file for good. Their children move up to the
 * nearest version above that stays; the tombstones record the IDs and
 * version strings.
 */
export function removeVersions(c: Core, file: Id, gone: string[]): void {
  if (gone.length === 0) return;
  const all = links(c, file);
  const removed = new Set(gone);
  for (const [id, p] of newParents(all, removed)) {
    c.db.run("UPDATE versions SET parent_id = ? WHERE id = ?", p === null ? null : unhex(p), unhex(id));
  }
  // detach first: a removed version may be the parent of another
  for (const id of gone) c.db.run("UPDATE versions SET parent_id = NULL WHERE id = ?", unhex(id));
  for (const id of gone) c.db.run("DELETE FROM versions WHERE id = ?", unhex(id));
}
