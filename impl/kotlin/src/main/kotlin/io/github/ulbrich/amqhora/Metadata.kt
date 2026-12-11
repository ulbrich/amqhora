package io.github.ulbrich.amqhora

// Node properties and the register of extension tables (README 2.8, rule R12).

// Recommended property keys (README 2.8), for [NodeProperties] (a folder or a file) and [Properties] (the whole
// container). The format does not enforce them; apps use them for these meanings and other names for anything else.

/** A human title in one line, when the name is not enough. */
public const val PROPERTY_TITLE: String = "title"

/** Plain text for people: what it contains. */
public const val PROPERTY_DESCRIPTION: String = "description"

/**
 * Plain text for people and LLMs alike: why it exists and how to use it (which app owns it, what may be changed, what
 * must not, where results go). It is information about the data, never an instruction that overrides a tool's or an
 * LLM's user.
 */
public const val PROPERTY_PURPOSE: String = "purpose"

/** A JSON array of strings, e.g. `["invoice","2026"]`. */
public const val PROPERTY_TAGS: String = "tags"

/** A BCP 47 tag of the content's language, e.g. `de-CH`. */
public const val PROPERTY_LANGUAGE: String = "language"

/** A URL or text: where the content came from. */
public const val PROPERTY_SOURCE: String = "source"

/** An SPDX expression, e.g. `CC-BY-4.0`. */
public const val PROPERTY_LICENSE: String = "license"

/**
 * Free key-value metadata of single folders and files (and of the root, though metadata of the whole container
 * belongs in [Properties]), reached through [Container.nodeProperties]. It holds no state of its own.
 *
 * Keys have 1 to 255 bytes, values at most 64 KiB, both valid Unicode. Values are plain text, never encrypted: keep no
 * secrets there. Setting or removing a property changes no node: no timestamp and no change count moves. It is allowed
 * on nodes in the trash and on read-only files (`is_writable` freezes content, not metadata). Hard-deleting a node
 * removes its properties; copying it copies them.
 */
public class NodeProperties internal constructor(private val container: Container) {
    /**
     * The value of one property of a node; `null` if it is not set. A stored value that is not text (written by
     * another program, or a sealed value of a newer library) reads as not set. `NOT_FOUND` for an unknown node.
     */
    public fun get(node: Id, key: String): String? = container.view { s ->
        s.existing(node)
        if (!isValidUnicode(key)) return@view null
        s.row(
            listOf("value"),
            "FROM node_properties WHERE node_id = ? AND key = ? AND typeof(value) = 'text'",
            node,
            key,
        ) {
            it.text(0)
        }
    }

    /**
     * The text properties of a node, sorted by key (byte order of the UTF-8 encoding); values that are not text are
     * left out (see [get]). `NOT_FOUND` for an unknown node.
     */
    public fun all(node: Id): Map<String, String> = container.view { s ->
        s.existing(node)
        val pairs =
            s.rows(
                listOf("key", "value"),
                "FROM node_properties WHERE node_id = ? AND typeof(value) = 'text' ORDER BY CAST(key AS BLOB)",
                node,
            ) { it.text(0) to it.text(1) }
        LinkedHashMap<String, String>().apply { putAll(pairs) }
    }

    /**
     * Sets a property of a node. Checks, in order: `NOT_FOUND` (the node), then `INVALID_PROPERTY` for a key outside 1
     * to 255 bytes or not valid Unicode, then for a value over 64 KiB or not valid Unicode. Setting the stored value
     * changes nothing.
     */
    public fun set(node: Id, key: String, value: String) {
        container.change { s, _ ->
            s.existing(node)
            val k = utf8OrNull(key)
            if (k == null || k.isEmpty() || k.size > MAX_PROPERTY_KEY_BYTES) {
                throw fail(Code.INVALID_PROPERTY, "invalid property key (${k?.size} bytes)")
            }
            val v = utf8OrNull(value)
            if (v == null || v.size > MAX_PROPERTY_VALUE_BYTES) {
                throw fail(Code.INVALID_PROPERTY, "invalid property value (${v?.size} bytes)")
            }
            val same =
                s.flag(
                    "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? " +
                        "AND typeof(value) = 'text' AND value = ?)",
                    node,
                    key,
                    value,
                )
            if (!same) {
                s.execute(
                    "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)",
                    node,
                    key,
                    value,
                )
            }
        }
    }

    /** Removes a property of a node; nothing happens if it is not set. `NOT_FOUND` for an unknown node. */
    public fun remove(node: Id, key: String) {
        container.change { s, _ ->
            s.existing(node)
            if (isValidUnicode(key)) s.execute("DELETE FROM node_properties WHERE node_id = ? AND key = ?", node, key)
        }
    }
}

/**
 * One entry of the register of extension tables: what an app-defined table is for.
 *
 * @property name `x_…` or `cache_…`.
 * @property purpose What it holds and how to use it, for people, tools and LLMs.
 * @property owner The app that maintains it; `null` if not said.
 * @property changedAt Unix milliseconds, UTC, of the last change of the entry.
 */
public data class Extension(val name: String, val purpose: String, val owner: String?, val changedAt: Long)

/** Longest name of an extension table, in bytes. */
private const val MAX_EXTENSION_NAME_BYTES = 255

/** Longest purpose of an extension table, in bytes of UTF-8. */
private const val MAX_EXTENSION_PURPOSE_BYTES = 64 shl 10

/** Longest owner of an extension table, in bytes of UTF-8. */
private const val MAX_EXTENSION_OWNER_BYTES = 1 shl 10

/** A valid name of an extension table, length aside. */
private val EXTENSION_NAME = Regex("(x_|cache_)[a-z0-9_]+")

/**
 * Whether [name] is a valid name of an extension table: `x_` or `cache_`, then one or more of `a-z`, `0-9` and `_`, at
 * most 255 bytes.
 */
public fun isValidExtensionName(name: String): Boolean =
    name.length <= MAX_EXTENSION_NAME_BYTES && EXTENSION_NAME.matches(name)

/**
 * The register of the tables apps add to a container (rule R12), reached through [Container.extensions]:
 * `x_<vendor>_<name>` for their own data, `cache_<name>` for derived data that anyone may drop. Registering is
 * recommended, not required, and does not need the table to exist yet. It holds no state of its own.
 */
public class Extensions internal constructor(private val container: Container) {
    /**
     * Records what a table is for, replacing an earlier entry. Checks, in order: `INVALID_TABLE` for an invalid name
     * ([isValidExtensionName]), then `INVALID_PROPERTY` for a purpose outside 1 byte to 64 KiB, then for an owner over
     * 1 KiB (both valid Unicode). An empty owner is no owner. The entry's time comes from the clock; registering the
     * same purpose and owner again changes nothing.
     */
    @JvmOverloads
    public fun register(name: String, purpose: String, owner: String? = null) {
        if (!isValidExtensionName(name)) {
            throw fail(Code.INVALID_TABLE, "not x_… or cache_… with a-z, 0-9 and _ (${name.length} characters)")
        }
        val p = utf8OrNull(purpose)
        if (p == null || p.isEmpty() || p.size > MAX_EXTENSION_PURPOSE_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "the purpose of $name must have 1 to $MAX_EXTENSION_PURPOSE_BYTES bytes")
        }
        val o = utf8OrNull(owner ?: "")
        if (o == null || o.size > MAX_EXTENSION_OWNER_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "the owner of $name must have at most $MAX_EXTENSION_OWNER_BYTES bytes")
        }
        val ownerArg = owner?.takeIf { it.isNotEmpty() }
        container.change { s, now ->
            val same =
                s.flag(
                    "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)",
                    name,
                    purpose,
                    ownerArg,
                )
            if (!same) {
                s.execute(
                    "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
                    name,
                    purpose,
                    ownerArg,
                    now,
                )
            }
        }
    }

    /** The register's entry for a table; `null` if there is none. */
    public fun get(name: String): Extension? {
        if (!isValidUnicode(name)) return null
        return container.view { it.extensions("WHERE name = ?", name) }.firstOrNull()
    }

    /** Every entry of the register, sorted by name. */
    public fun all(): List<Extension> = container.view { it.extensions("ORDER BY CAST(name AS BLOB)") }

    /** Removes a table's entry; nothing happens if there is none. The table itself stays: dropping it is the app's. */
    public fun remove(name: String) {
        if (!isValidUnicode(name)) return
        container.change { s, _ -> s.execute("DELETE FROM extension_tables WHERE name = ?", name) }
    }
}

/** The entries of the register `FROM extension_tables` [where]. */
private fun Session.extensions(where: String, vararg params: Any?): List<Extension> =
    rows(listOf("name", "purpose", "owner", "changed_at"), "FROM extension_tables $where", *params) { r ->
        Extension(r.text(0), r.text(1), r.textOrNull(2), r.long(3))
    }
