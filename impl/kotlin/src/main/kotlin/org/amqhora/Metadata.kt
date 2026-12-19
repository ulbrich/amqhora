package org.amqhora

// Node properties and the register of extension tables (README 2.8, rule R12).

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
            ) {
                checkPropertyRow(it.text(0), it.value(1))
                it.text(0) to it.text(1)
            }
        LinkedHashMap<String, String>().apply { putAll(pairs) }
    }

    /**
     * Sets a property of a node. Checks, in order: `NOT_FOUND` (the node), then `INVALID_PROPERTY` for a key outside 1
     * to 255 bytes or not valid Unicode, then for a value over 64 KiB or not valid Unicode. Setting the stored value
     * changes nothing.
     */
    public fun set(node: Id, key: String, value: String) {
        container.change {
            s,
            _,
            ->
            if (s.checkSetNodeProperty(node, key, value)) s.applySetNodeProperty(node, key, value)
        }
    }

    /** Removes a property of a node; nothing happens if it is not set. `NOT_FOUND` for an unknown node. */
    public fun remove(node: Id, key: String) {
        container.change { s, _ -> if (s.checkRemoveNodeProperty(node, key)) s.applyRemoveNodeProperty(node, key) }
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
public class Extension internal constructor(
    public val name: String,
    public val purpose: String,
    public val owner: String?,
    public val changedAt: Long,
) {
    private fun parts(): List<Any?> = listOf(name, purpose, owner, changedAt)

    override fun equals(other: Any?): Boolean = this === other || other is Extension && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    override fun toString(): String = describe(
        "Extension",
        "name" to name,
        "purpose" to purpose,
        "owner" to owner,
        "changedAt" to changedAt,
    )
}

/** Longest name of an extension table, in bytes. */
internal const val MAX_EXTENSION_NAME_BYTES = 255

/** Longest purpose of an extension table, in bytes of UTF-8. */
private const val MAX_EXTENSION_PURPOSE_BYTES = 64 shl 10

/** Longest owner of an extension table, in bytes of UTF-8. */
private const val MAX_EXTENSION_OWNER_BYTES = 1 shl 10

/** A valid name of an extension table, length aside. */
internal val EXTENSION_NAME = Regex("(x_|cache_)[a-z0-9_]+")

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
        checkRegisterExtension(name, purpose, owner)
        val ownerArg = owner?.takeIf { it.isNotEmpty() }
        container.change { s, now ->
            if (s.registerChanges(name, purpose, ownerArg)) s.applyRegisterExtension(name, purpose, ownerArg, now)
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
        // a name that is not valid Unicode is never registered
        if (!isValidUnicode(name)) return
        container.change { s, _ -> s.applyRemoveExtension(name) }
    }
}

/** Whether registering [name] with [purpose] and [owner] changes the register: not if it holds the same. */
private fun Session.registerChanges(name: String, purpose: String, owner: String?): Boolean = !flag(
    "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)",
    name,
    purpose,
    owner,
)

private fun Session.applyRegisterExtension(name: String, purpose: String, owner: String?, now: Long) {
    execute(
        "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
        name,
        purpose,
        owner,
        now,
    )
}

private fun Session.applyRemoveExtension(name: String) {
    execute("DELETE FROM extension_tables WHERE name = ?", name)
}

/** The entries of the register `FROM extension_tables` [where]. */
private fun Session.extensions(where: String, vararg params: Any?): List<Extension> =
    rows(listOf("name", "purpose", "owner", "changed_at"), "FROM extension_tables $where", *params) { r ->
        checkExtensionRow(r.text(0), r.text(1), r.textOrNull(2))
        Extension(r.text(0), r.text(1), r.textOrNull(2), r.long(3))
    }

/** The checks of `set_node_property`, in the order of SPECIFICATION 3.3; whether it changes the stored value. */
private fun Session.checkSetNodeProperty(node: Id, key: String, value: String): Boolean {
    need(nodeOrNull(node), Code.NOT_FOUND) { "no node $node" }
    checkProperty(key, value) // INVALID_PROPERTY (key), INVALID_PROPERTY (value)
    return !flag(
        "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? " +
            "AND typeof(value) = 'text' AND value = ?)",
        node,
        key,
        value,
    )
}

private fun Session.applySetNodeProperty(node: Id, key: String, value: String) {
    execute("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", node, key, value)
}

/**
 * The checks of `remove_node_property`, in the order of SPECIFICATION 3.3; whether there may be something to remove: a
 * key that is not valid Unicode is never set.
 */
private fun Session.checkRemoveNodeProperty(node: Id, key: String): Boolean {
    need(nodeOrNull(node), Code.NOT_FOUND) { "no node $node" }
    return isValidUnicode(key)
}

private fun Session.applyRemoveNodeProperty(node: Id, key: String) {
    execute("DELETE FROM node_properties WHERE node_id = ? AND key = ?", node, key)
}

/** The checks of `register_extension`, in the order of SPECIFICATION 3.3. */
private fun checkRegisterExtension(name: String, purpose: String, owner: String?) {
    ensure(isValidExtensionName(name), Code.INVALID_TABLE) {
        "not x_… or cache_… with a-z, 0-9 and _ (${name.length} characters)"
    }
    val p = utf8OrNull(purpose)
    ensure(p != null && p.isNotEmpty() && p.size <= MAX_EXTENSION_PURPOSE_BYTES, Code.INVALID_PROPERTY) {
        "the purpose of $name must have 1 to $MAX_EXTENSION_PURPOSE_BYTES bytes"
    }
    val o = utf8OrNull(owner ?: "")
    ensure(o != null && o.size <= MAX_EXTENSION_OWNER_BYTES, Code.INVALID_PROPERTY) {
        "the owner of $name must have at most $MAX_EXTENSION_OWNER_BYTES bytes"
    }
}
