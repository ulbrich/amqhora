// Previews (SPECIFICATION 2.9): images of nodes, and of the container as the
// root's. The library stores them raw and never decodes them; a file with
// sealed content has sealed previews.

import { createHash } from "node:crypto";
import { type Core, hex, idOf } from "./core.ts";
import { be32, sealContext, sealedOverhead } from "./crypto.ts";
import { ensure } from "./errors.ts";
import { Id } from "./id.ts";
import { checkPreview } from "./rows.ts";
import { storedText, time } from "./core.ts";

/** The smallest and largest longest side of a preview, in pixels. */
export const minPreviewPx = 16;
export const maxPreviewPx = 4096;

/** An image of a node that file managers and apps can show without opening the app. */
export interface Preview {
  readonly node: Id;
  /** The longest side in pixels, as the app said. */
  readonly maxPx: number;
  /** image/png, image/jpeg or image/webp. */
  readonly mediaType: string;
  readonly image: Uint8Array;
  readonly createdAt: number;
  /** Stored encrypted, as every preview of a file with sealed content. */
  readonly sealed: boolean;
}

/** The media type of an image from its magic number, or null for anything but PNG, JPEG and WebP. */
export function previewMediaType(image: Uint8Array): string | null {
  const starts = (p: number[]): boolean => image.length >= p.length && p.every((b, i) => image[i] === b);
  if (starts([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return "image/png";
  if (starts([0xff, 0xd8, 0xff])) return "image/jpeg";
  if (
    image.length >= 12 &&
    starts([0x52, 0x49, 0x46, 0x46]) &&
    Buffer.from(image.subarray(8, 12)).toString("latin1") === "WEBP"
  )
    return "image/webp";
  return null;
}

function context(node: Id, maxPx: number): Uint8Array {
  return sealContext("previews.data", node.raw, be32(maxPx));
}

/** A node's previews as stored, smallest first: sealed images sealed. */
export function previewRows(c: Core, node: Id): Preview[] {
  return c.db
    .all(
      "SELECT max_px, CAST(media_type AS BLOB) AS media_type, encryption, encryption IS NOT NULL AS sealed, data, " +
        "created_at " +
        "FROM previews WHERE node_id = ? ORDER BY max_px",
      node.raw,
    )
    .map((r) => {
      checkPreview(r.max_px ?? null, r.media_type ?? null, r.encryption ?? null);
      return {
        node,
        maxPx: Number(r.max_px),
        mediaType: storedText(r.media_type ?? null),
        image: r.data as Uint8Array,
        createdAt: time(r.created_at ?? null),
        sealed: r.sealed === 1,
      };
    });
}

/** The image of a preview row: opened if sealed (LOCKED, CORRUPT). */
export function previewImage(c: Core, p: Preview): Uint8Array {
  return p.sealed ? c.open(context(p.node, p.maxPx), p.image) : p.image;
}

/** Stores a preview, replacing the one of its size; a sealed one draws a nonce. */
export function insertPreview(
  c: Core,
  node: Id,
  maxPx: number,
  mediaType: string,
  image: Uint8Array,
  sealed: boolean,
  now: number,
): void {
  const data = sealed ? c.seal(context(node, maxPx), image) : image;
  c.db.run(
    "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
    node.raw,
    maxPx,
    mediaType,
    sealed ? "xchacha20poly1305" : null,
    data,
    now,
  );
}

/** Seals the node's previews that are not sealed yet, by max_px; whether there were any. */
export function sealPreviews(c: Core, node: Id): boolean {
  let any = false;
  for (const p of previewRows(c, node)) {
    if (p.sealed) continue;
    c.db.run(
      "UPDATE previews SET data = ?, encryption = 'xchacha20poly1305' WHERE node_id = ? AND max_px = ?",
      c.seal(context(node, p.maxPx), p.image),
      node.raw,
      p.maxPx,
    );
    any = true;
  }
  return any;
}

function hasSealedContent(c: Core, node: Id): boolean {
  return c.db.flag(
    "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
      "WHERE v.node_id = ? AND b.encryption IS NOT NULL)",
    node.raw,
  );
}

const equal = (a: Uint8Array, b: Uint8Array): boolean => Buffer.compare(a, b) === 0;

/** set_preview. Order: SPECIFICATION 3.3. */
export function setPreview(c: Core, node: Id, image: Uint8Array, maxPx: number): void {
  c.change((now) => {
    c.existing(node); // NOT_FOUND
    ensure(
      Number.isInteger(maxPx) && maxPx >= minPreviewPx && maxPx <= maxPreviewPx,
      "INVALID_PREVIEW",
      `a preview has ${minPreviewPx} to ${maxPreviewPx} pixels, not ${maxPx}`,
    );
    const mediaType = image instanceof Uint8Array ? previewMediaType(image) : null;
    ensure(mediaType !== null, "INVALID_PREVIEW", "a preview is a PNG, JPEG or WebP image");
    const sealed = hasSealedContent(c, node);
    if (sealed) c.requireKey(); // NOT_ENCRYPTED, LOCKED
    let same = false;
    for (const q of previewRows(c, node)) {
      if (q.maxPx === maxPx && q.sealed === sealed) same = equal(previewImage(c, q), image); // CORRUPT
    }
    if (same) return;
    insertPreview(c, node, maxPx, mediaType!, image, sealed, now);
  });
}

/** use_as_container_preview. */
export function useAsContainerPreview(c: Core, node: Id): void {
  c.change((now) => {
    const n = c.existing(node); // NOT_FOUND
    ensure(n.kind !== "root", "IS_ROOT", "the root's previews are the container's already");
    const theirs = previewRows(c, node);
    if (theirs.some((p) => p.sealed)) c.requireKey(); // NOT_ENCRYPTED, LOCKED
    const ours = previewRows(c, Id.root);
    const same =
      theirs.length === ours.length &&
      theirs.every(
        (p, i) =>
          p.maxPx === ours[i]!.maxPx &&
          p.sealed === ours[i]!.sealed &&
          equal(previewImage(c, p), previewImage(c, ours[i]!)),
      );
    if (same) return;
    const images = theirs.map((p) => previewImage(c, p)); // CORRUPT
    c.db.run("DELETE FROM previews WHERE node_id = ?", Id.root.raw);
    theirs.forEach((p, i) => insertPreview(c, Id.root, p.maxPx, p.mediaType, images[i]!, p.sealed, now));
  });
}

/** remove_previews. */
export function removePreviews(c: Core, node: Id): void {
  c.change(() => {
    c.existing(node); // NOT_FOUND
    c.db.run("DELETE FROM previews WHERE node_id = ?", node.raw);
  });
}

/** A node's previews with their images, smallest first (NOT_FOUND; LOCKED for sealed ones). */
export function nodePreviews(c: Core, node: Id): Preview[] {
  c.existing(node);
  return previewRows(c, node).map((p) => ({ ...p, image: previewImage(c, p) }));
}

/** The previews of the dump. */
export function dumpPreviews(c: Core): {
  node: string;
  max_px: number;
  media_type: string;
  hash: string | null;
  size: number;
  created_at: number;
  sealed: boolean;
}[] {
  return c.db
    .all(
      "SELECT node_id, max_px, CAST(media_type AS BLOB) AS media_type, encryption, encryption IS NOT NULL AS sealed, " +
        "data, created_at " +
        "FROM previews ORDER BY node_id, max_px",
    )
    .map((r) => {
      checkPreview(r.max_px ?? null, r.media_type ?? null, r.encryption ?? null);
      const p: Preview = {
        node: idOf(r.node_id ?? null),
        maxPx: Number(r.max_px),
        mediaType: storedText(r.media_type ?? null),
        image: r.data as Uint8Array,
        createdAt: time(r.created_at ?? null),
        sealed: r.sealed === 1,
      };
      const readable = !p.sealed || c.key !== null;
      return {
        node: p.node.hex,
        max_px: p.maxPx,
        media_type: p.mediaType,
        hash: readable ? hex(createHash("sha256").update(previewImage(c, p)).digest()) : null,
        size: p.image.length - (p.sealed ? sealedOverhead : 0),
        created_at: p.createdAt,
        sealed: p.sealed,
      };
    });
}
