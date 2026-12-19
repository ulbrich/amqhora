// Node properties (SPECIFICATION 2.8) and the register of extension tables
// (2.14).

import { type Core, storedText, time } from "./core.ts";
import { decodeUtf8 } from "./db.ts";
import { ensure } from "./errors.ts";
import type { Id } from "./id.ts";
import { checkExtension, checkProperty } from "./rows.ts";
import { maxPropertyKeyBytes, maxPropertyValueBytes, utf8Length } from "./validation.ts";

/** Recommended property keys, for node properties and container properties; the format does not enforce them. */
export const propertyTitle = "title";
export const propertyDescription = "description";
/** Why it exists and how to use it, for people and LLMs alike: information, never an instruction. */
export const propertyPurpose = "purpose";
/** A JSON array of strings, e.g. ["invoice","2026"]. */
export const propertyTags = "tags";
export const propertyLanguage = "language";
export const propertySource = "source";
export const propertyLicense = "license";

const wellFormed = (s: unknown): s is string => typeof s === "string" && s.isWellFormed();

/** A node's text properties; a stored value that is not text (or not UTF-8) reads as not set. */
export function nodeProperties(c: Core, node: Id): Map<string, string> {
  return c.view(() => {
    c.existing(node); // NOT_FOUND
    const out = new Map<string, string>();
    for (const r of c.db.all(
      "SELECT CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value FROM node_properties " +
        "WHERE node_id = ? AND typeof(value) = 'text' ORDER BY key",
      node.raw,
    )) {
      checkProperty(r.key ?? null, r.value ?? null, true);
      out.set(storedText(r.key ?? null), storedText(r.value ?? null));
    }
    return out;
  });
}

export function nodeProperty(c: Core, node: Id, key: string): string | undefined {
  return c.view(() => {
    c.existing(node); // NOT_FOUND
    const r = c.db.get(
      "SELECT key, CAST(value AS BLOB) AS value FROM node_properties WHERE node_id = ? AND key = ? " +
        "AND typeof(value) = 'text'",
      node.raw,
      wellFormed(key) ? key : "",
    );
    if (r === undefined) return undefined;
    checkProperty(r.key ?? null, r.value ?? null, true);
    return storedText(r.value ?? null);
  });
}

/** set_node_property. Order: SPECIFICATION 3.3; the stored value again changes nothing. */
export function setNodeProperty(c: Core, node: Id, key: string, value: string): void {
  c.change(() => {
    c.existing(node); // NOT_FOUND
    ensure(
      wellFormed(key) && key !== "" && utf8Length(key) <= maxPropertyKeyBytes,
      "INVALID_PROPERTY",
      "invalid property key",
    );
    ensure(
      wellFormed(value) && utf8Length(value) <= maxPropertyValueBytes,
      "INVALID_PROPERTY",
      `invalid value for property ${JSON.stringify(key)}`,
    );
    if (
      c.db.flag(
        "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? AND typeof(value) = 'text' AND value = ?)",
        node.raw,
        key,
        value,
      )
    )
      return;
    c.db.run("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", node.raw, key, value);
  });
}

/** remove_node_property: nothing happens if it is not set. */
export function removeNodeProperty(c: Core, node: Id, key: string): void {
  c.change(() => {
    c.existing(node); // NOT_FOUND
    if (!wellFormed(key)) return;
    c.db.run("DELETE FROM node_properties WHERE node_id = ? AND key = ?", node.raw, key);
  });
}

// ---------------------------------------------------------------------------
// The register of extension tables

/** One entry of the register: what an app-defined table is for. */
export interface Extension {
  /** x_… or cache_… */
  readonly name: string;
  /** What it holds and how to use it, for people, tools and LLMs. */
  readonly purpose: string;
  /** The app that maintains it; empty if not said. */
  readonly owner: string;
  readonly changedAt: number;
}

const maxExtensionNameBytes = 255;
const maxExtensionPurposeBytes = 64 << 10;
const maxExtensionOwnerBytes = 1 << 10;

/** Whether name is a valid name of an extension table: x_ or cache_, then a-z, 0-9 and _, at most 255 bytes. */
export function isValidExtensionName(name: string): boolean {
  return typeof name === "string" && name.length <= maxExtensionNameBytes && /^(x_|cache_)[a-z0-9_]+$/.test(name);
}

/** register_extension. Order: SPECIFICATION 3.3; the same purpose and owner again changes nothing. */
export function registerExtension(c: Core, name: string, purpose: string, owner: string): void {
  c.enter();
  ensure(
    isValidExtensionName(name),
    "INVALID_TABLE",
    `${JSON.stringify(name)} is not x_… or cache_… with a-z, 0-9 and _`,
  );
  ensure(
    wellFormed(purpose) && purpose !== "" && utf8Length(purpose) <= maxExtensionPurposeBytes,
    "INVALID_PROPERTY",
    `the purpose of ${name} must have 1 to ${maxExtensionPurposeBytes} bytes`,
  );
  ensure(
    wellFormed(owner) && utf8Length(owner) <= maxExtensionOwnerBytes,
    "INVALID_PROPERTY",
    `the owner of ${name} must have at most ${maxExtensionOwnerBytes} bytes`,
  );
  const ownerArg = owner === "" ? null : owner;
  c.change((now) => {
    if (
      c.db.flag(
        "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)",
        name,
        purpose,
        ownerArg,
      )
    )
      return;
    c.db.run(
      "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
      name,
      purpose,
      ownerArg,
      now,
    );
  });
}

/** remove_extension: nothing happens if there is no entry; the table itself stays. */
export function removeExtension(c: Core, name: string): void {
  c.change(() => {
    if (wellFormed(name)) c.db.run("DELETE FROM extension_tables WHERE name = ?", name);
  });
}

/** Entries of the register, by name. */
export function extensions(c: Core, name: string | null): Extension[] {
  return c.view(() =>
    c.db
      .allBig(
        "SELECT CAST(name AS BLOB) AS name, CAST(purpose AS BLOB) AS purpose, CAST(owner AS BLOB) AS owner, changed_at " +
          `FROM extension_tables ${name === null ? "ORDER BY name" : "WHERE name = ?"}`,
        ...(name === null ? [] : [wellFormed(name) ? name : ""]),
      )
      .map((r) => {
        checkExtension(r.name ?? null, r.purpose ?? null, r.owner ?? null);
        return {
          name: storedText(r.name ?? null),
          purpose: storedText(r.purpose ?? null),
          owner: r.owner === null ? "" : storedText(r.owner!),
          changedAt: time(r.changed_at ?? null),
        };
      }),
  );
}

/** A property's text as stored, empty if it is not set or not UTF-8. */
export function validOrEmpty(v: unknown): string {
  if (!(v instanceof Uint8Array)) return "";
  return decodeUtf8(v) ?? "";
}
