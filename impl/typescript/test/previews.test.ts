// What the conformance tests cannot reach about previews: the choice of a
// size, the container's preview, previews marked sealed by another program,
// previews sealed with their content, and the media types from magic numbers.

import assert from "node:assert/strict";
import { join } from "node:path";
import { describe, it } from "node:test";
import { Id, memory, previewMediaType } from "../src/index.ts";
import { createForTesting, dumpForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, tempDir } from "./helpers.ts";
import { rawSql } from "./raw.ts";

const dir = tempDir();
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

/** A PNG as far as its magic number goes, then the tag. */
const png = (tag: string): Uint8Array =>
  Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...bytes(tag)]);

describe("previews", () => {
  it("give the smallest at least as large as asked, else the largest", () => {
    const c = createForTesting(memory);
    try {
      const file = c.createFile(Id.root, "a.txt");
      assert.equal(c.previews.get(file, 64), undefined);
      for (const px of [256, 32, 1024]) c.previews.set(file, png(String.fromCharCode(97 + (px % 26))), px);
      for (const [minPx, want] of [
        [1, 32],
        [32, 32],
        [33, 256],
        [256, 256],
        [1000, 1024],
        [4096, 1024],
      ] as const) {
        const p = c.previews.get(file, minPx)!;
        assert.equal(p.maxPx, want, `${minPx}`);
        assert.equal(p.mediaType, "image/png");
      }
      assert.deepEqual(
        c.previews.all(file).map((p) => p.maxPx),
        [32, 256, 1024],
      );
      assert.equal(
        codeOf(() => c.previews.get(Id.parse("0000000000000000000000000000abcd"), 1)),
        "NOT_FOUND",
      );
    } finally {
      c.close();
    }
  });

  it("of the container are the root's", () => {
    const c = createForTesting(memory);
    try {
      c.previews.setContainer(png("cover"), 128);
      const p = c.previews.container(512)!;
      assert.deepEqual(p.image, png("cover"));
      assert.ok(p.node.equals(Id.root));
      assert.equal(
        codeOf(() => c.previews.setContainer(bytes("GIF89a"), 128)),
        "INVALID_PREVIEW",
      );
    } finally {
      c.close();
    }
  });

  it("marked sealed by another program need the key (LOCKED)", () => {
    const path = join(dir, "p.amqhora");
    const c = createForTesting(path);
    c.previews.setContainer(png("cover"), 128);
    c.close();
    rawSql(path, "UPDATE previews SET encryption = 'xchacha20poly1305'");
    const d = openForTesting(path);
    try {
      assert.equal(
        codeOf(() => d.previews.container(1)),
        "LOCKED",
      );
    } finally {
      d.close();
    }
  });

  it("are sealed with the content: those before and after, and none can be set while locked", () => {
    const c = createForTesting(memory, cheap);
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f");
      c.previews.set(f, png("before"), 64);
      assert.equal(c.previews.all(f)[0]!.sealed, false);
      c.write(f, bytes("x"), { mediaType: "text/plain", sealing: "sealed" });
      c.previews.set(f, png("after"), 128);
      const all = c.previews.all(f);
      assert.ok(
        all.every((p) => p.sealed),
        JSON.stringify(all),
      );
      assert.deepEqual(all[0]!.image, png("before"));
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.previews.set(f, png("locked"), 32)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.previews.useAsContainer(f)),
        "LOCKED",
      );
      const d = dumpForTesting(c);
      assert.ok(
        d.previews.every((p) => p.hash === null && p.size > 0),
        JSON.stringify(d.previews),
      );
    } finally {
      c.close();
    }
  });

  it("are PNG, JPEG or WebP by their magic numbers", () => {
    assert.equal(previewMediaType(png("rest")), "image/png");
    assert.equal(previewMediaType(Uint8Array.from([0xff, 0xd8, 0xff, 0xe0])), "image/jpeg");
    assert.equal(previewMediaType(bytes("RIFF\0\0\0\0WEBPVP8 ")), "image/webp");
    assert.equal(previewMediaType(bytes("RIFF\0\0\0\0WEB")), null);
    assert.equal(previewMediaType(bytes("GIF89a")), null);
    assert.equal(previewMediaType(new Uint8Array()), null);
  });
});
