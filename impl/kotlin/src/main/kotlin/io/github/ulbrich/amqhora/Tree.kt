package io.github.ulbrich.amqhora

// Reading and changing the tree. The checks, and their order, follow `spec/Amqhora/Tree.lean` (SPECIFICATION 3.3).

/** The node with this ID, or `NOT_FOUND`. */
internal fun Session.existing(id: Id): Node =
    nodes("WHERE id = ?", id).firstOrNull() ?: throw fail(Code.NOT_FOUND, "no node $id")

/** The node with this ID, which must be a folder or the root: `NOT_FOUND`, `NOT_A_FOLDER` for a file. */
internal fun Session.folder(id: Id): Node {
    val n = existing(id)
    if (n.isFile) throw fail(Code.NOT_A_FOLDER, "node $id is a file")
    return n
}

/** Orders nodes by name (byte order, a sealed name while locked first), then ID. */
internal val BY_NAME_THEN_ID: Comparator<Node> =
    Comparator { a, b ->
        val an = a.name
        val bn = b.name
        val byName =
            when {
                an == null && bn == null -> 0
                an == null -> -1
                bn == null -> 1
                else -> compareUtf8(an, bn)
            }
        if (byName != 0) byName else a.id.compareTo(b.id)
    }

/** The children of [parent] that pass [filter], sorted by name, then ID. */
internal fun Session.sortedChildren(parent: Id, filter: String): List<Node> {
    existing(parent)
    return nodes("WHERE parent_id = ?$filter", parent).sortedWith(BY_NAME_THEN_ID)
}

internal fun Session.nodeAt(path: String): Node {
    var current = existing(Id.ROOT)
    for (name in path.split('/').filter { it.isNotEmpty() }) {
        // a name that is not valid Unicode is no stored name
        val plain = if (isValidUnicode(name)) name else null
        val next =
            nodes(
                "WHERE parent_id = ? AND deleted_at IS NULL AND " +
                    "((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
                current.id,
                plain,
                nameMac(name),
            ).firstOrNull()
        if (next == null) {
            if (key == null &&
                flag(
                    "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL " +
                        "AND typeof(name) = 'blob')",
                    current.id,
                )
            ) {
                throw fail(Code.LOCKED, "the container is locked")
            }
            throw fail(Code.NOT_FOUND, "no node of that name in ${current.id}")
        }
        current = next
    }
    return current
}

internal fun Session.pathOf(id: Id): String {
    val names = ArrayList<String>()
    var n = existing(id)
    while (!n.isRoot) {
        // a chain of parents longer than the deepest a node may be is damage, also one that loops
        val parent = n.parent
        if (parent == null || names.size >= MAX_DEPTH) {
            throw fail(Code.CORRUPT, "node $id is more than $MAX_DEPTH levels deep")
        }
        if (n.nameSealed && key == null) throw fail(Code.LOCKED, "the path has a sealed name")
        names.add(n.name ?: "")
        n = existing(parent)
    }
    return names.asReversed().joinToString("/")
}

/** What creating a folder or file does with the new node's ID inside its transaction. */
internal fun Session.createBody(kind: Kind, parent: Id, name: String, sealed: Boolean, id: Id, now: Long) {
    checkName(name)
    folder(parent)
    if (inTrash(parent)) throw fail(Code.IN_TRASH, "the parent is in the trash")
    keyForName(sealed, parent, sealed, id)
    if (nameTaken(parent, name, nameMac(name), id)) throw fail(Code.NAME_TAKEN, "the name exists in $parent")
    if (depth(parent) + 1 > MAX_DEPTH) throw fail(Code.NESTED_TOO_DEEP, "more than $MAX_DEPTH levels deep")
    val (value, mac) = storedName(id, name, sealed)
    execute(
        "INSERT INTO nodes (id, parent_id, type, name, name_mac, created_at, updated_at, changed_at) " +
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        id,
        parent,
        kind.text,
        value,
        mac,
        now,
        now,
        now,
    )
}

/** The parent of a node other than the root; [IS_ROOT][Code.IS_ROOT] with [message] for the root. */
private fun Node.parentOrIsRoot(message: String): Id {
    val p = parent
    if (isRoot || p == null) throw fail(Code.IS_ROOT, message)
    return p
}

internal fun Session.rename(id: Id, name: String, now: Long) {
    val n = existing(id)
    val parent = n.parentOrIsRoot("the root has no name")
    checkName(name)
    // a sealed name is sealed again
    if (n.nameSealed || !n.isDeleted) keyForName(n.nameSealed, parent, n.nameSealed, id)
    if (!n.isDeleted && nameTaken(parent, name, nameMac(name), id)) {
        throw fail(Code.NAME_TAKEN, "the name exists in $parent")
    }
    if (n.name == name) return
    val (value, mac) = storedName(id, name, n.nameSealed)
    modify(id, "name = ?, name_mac = ?, changed_at = ?", value, mac, now)
}

internal fun Session.move(id: Id, into: Id, now: Long) {
    val n = existing(id)
    val parent = n.parentOrIsRoot("the root cannot be moved")
    folder(into)
    if (isAncestorOrSelf(id, into)) throw fail(Code.CYCLE, "a folder cannot move into itself")
    if (inTrash(into)) throw fail(Code.IN_TRASH, "the target folder is in the trash")
    if (!n.isDeleted) {
        keyForName(false, into, n.nameSealed, id)
        val (plain, mac) = ownName(n)
        if (nameTaken(into, plain, mac, id)) throw fail(Code.NAME_TAKEN, "the name of $id exists in $into")
    }
    if (depth(into) + 1 + height(id) > MAX_DEPTH) {
        throw fail(Code.NESTED_TOO_DEEP, "the moved nodes would be more than $MAX_DEPTH levels deep")
    }
    if (parent == into) return
    modify(id, "parent_id = ?, changed_at = ?", into, now)
}

/**
 * [move] under a new name, in one change: the checks of move with rename's name checks after the target's lookup;
 * `NAME_TAKEN` is about the new name in [into]. Staying in the folder is a rename, which a folder in the trash allows.
 */
internal fun Session.moveAs(id: Id, into: Id, name: String, now: Long) {
    val n = existing(id)
    val parent = n.parentOrIsRoot("the root cannot be moved")
    folder(into)
    checkName(name)
    if (isAncestorOrSelf(id, into)) throw fail(Code.CYCLE, "a folder cannot move into itself")
    val stays = parent == into
    if (!stays && inTrash(into)) throw fail(Code.IN_TRASH, "the target folder is in the trash")
    // a sealed name is sealed again
    if (n.nameSealed || !n.isDeleted) keyForName(n.nameSealed, into, n.nameSealed, id)
    if (!n.isDeleted && nameTaken(into, name, nameMac(name), id)) {
        throw fail(Code.NAME_TAKEN, "the name exists in $into")
    }
    if (depth(into) + 1 + height(id) > MAX_DEPTH) {
        throw fail(Code.NESTED_TOO_DEEP, "the moved nodes would be more than $MAX_DEPTH levels deep")
    }
    if (n.name == name) {
        if (stays) return
        // the same name keeps its stored form: a sealed one is not sealed anew
        modify(id, "parent_id = ?, changed_at = ?", into, now)
        return
    }
    val (value, mac) = storedName(id, name, n.nameSealed)
    // the trigger nodes_parent_update runs whenever parent_id is set, also to the same folder, and refuses one in
    // the trash
    if (stays) {
        modify(id, "name = ?, name_mac = ?, changed_at = ?", value, mac, now)
    } else {
        modify(id, "parent_id = ?, name = ?, name_mac = ?, changed_at = ?", into, value, mac, now)
    }
}

/** The role of a node (`nodes.role`); `null` without one, `CORRUPT` if it is not UTF-8. */
internal fun Session.role(id: Id): String? {
    existing(id)
    return row(listOf("role"), "FROM nodes WHERE id = ?", id) { it.textOrNull(0) }
}

internal fun Session.softDelete(id: Id, now: Long) {
    val n = existing(id)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root cannot be deleted")
    if (n.isDeleted) throw fail(Code.IN_TRASH, "already in the trash")
    if (subtreeHasNonDeletable(id)) {
        throw fail(Code.NOT_DELETABLE, "the node or something inside it is not deletable")
    }
    modify(id, "deleted_at = ?, changed_at = ?", now, now)
}

internal fun Session.restore(id: Id, newName: String?, now: Long) {
    val n = existing(id)
    val parent = n.parentOrIsRoot("the root is never in the trash")
    if (!n.isDeleted) throw fail(Code.NOT_IN_TRASH, "not soft-deleted")
    // the stored name is valid; a sealed one reads as empty while locked
    if (newName != null) checkName(newName)
    // a new name of a sealed node is sealed
    keyForName(newName != null && n.nameSealed, parent, n.nameSealed, id)
    val (plain, mac) = if (newName != null) newName to nameMac(newName) else ownName(n)
    if (nameTaken(parent, plain, mac, id)) throw fail(Code.NAME_TAKEN, "the name exists in $parent")
    if (newName == null) {
        modify(id, "deleted_at = NULL, changed_at = ?", now)
    } else {
        val (value, newMac) = storedName(id, newName, n.nameSealed)
        modify(id, "name = ?, name_mac = ?, deleted_at = NULL, changed_at = ?", value, newMac, now)
    }
}

internal fun Session.purge(id: Id) {
    val n = existing(id)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root cannot be deleted")
    if (subtreeHasNonDeletable(id)) {
        throw fail(Code.NOT_DELETABLE, "the node or something inside it is not deletable")
    }
    execute("DELETE FROM nodes WHERE id = ?", id)
}

internal fun Session.setDeletable(id: Id, deletable: Boolean, now: Long) {
    val n = existing(id)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root has no flags")
    if (n.isDeletable == deletable) return
    modify(id, "is_deletable = ?, changed_at = ?", deletable, now)
}

internal fun Session.setWritable(id: Id, writable: Boolean, now: Long) {
    val n = existing(id)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root has no flags")
    if (!n.isFile) throw fail(Code.NOT_A_FILE, "node $id is not a file")
    if (n.isWritable == writable) return
    modify(id, "is_writable = ?, changed_at = ?", writable, now)
}

/** Changes columns of one node and counts the change. */
internal fun Session.modify(id: Id, assignments: String, vararg args: Any?) {
    execute("UPDATE nodes SET $assignments, $COUNT_CHANGE WHERE id = ?", *args, id)
}

/**
 * Whether a node in [parent] that is not soft-deleted, other than [except], has the plain name or, sealed, the MAC.
 * Either may be `null`: while locked only sealed names compare, by their MACs.
 */
internal fun Session.nameTaken(parent: Id, plain: String?, mac: ByteArray?, except: Id): Boolean = flag(
    "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " +
        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))",
    parent,
    except,
    plain,
    mac,
)

/** What [nameTaken] compares for a node's current name. */
internal fun Session.ownName(n: Node): Pair<String?, ByteArray?> {
    if (!n.nameSealed) return n.name to nameMac(n.nameOrEmpty)
    // the stored keyed hash: only the library needs it
    val mac = row(listOf("name_mac"), "FROM nodes WHERE id = ?", n.id) { it.blobOrNull(0) }
    return (if (key == null) null else n.name) to mac
}

/**
 * Requires the key to seal a name ([seal]), or to compare a name that is sealed (or not, [sealed]) with the names in
 * [parent]: when one there, other than [except] and not soft-deleted, is of the other kind.
 */
internal fun Session.keyForName(seal: Boolean, parent: Id, sealed: Boolean, except: Id) {
    if (!seal &&
        !flag(
            "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " +
                "AND (typeof(name) = 'blob') <> ?)",
            parent,
            except,
            sealed,
        )
    ) {
        return
    }
    requireKey()
}

/** The `name` and `name_mac` columns of a node's name. */
internal fun Session.storedName(id: Id, name: String, sealed: Boolean): Pair<SqlValue, ByteArray?> {
    if (!sealed) return SqlValue.text(name) to null
    val bytes = utf8OrNull(name) ?: throw fail(Code.INVALID_NAME, "invalid name")
    return SqlValue.Blob(seal(nameContext(id), bytes)) to nameMac(name)
}

/** Whether [id] is [target] or one of its ancestors. */
internal fun Session.isAncestorOrSelf(id: Id, target: Id): Boolean = flag(
    """WITH RECURSIVE up(id) AS (
             SELECT ?1
             UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
           ) SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)""",
    target,
    id,
)

/** How many ancestors [id] has; it stops counting past [MAX_DEPTH]. */
internal fun Session.depth(id: Id): Long = long(
    """WITH RECURSIVE up(id, depth) AS (
             SELECT ?, 0
             UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id
             WHERE n.parent_id IS NOT NULL AND up.depth <= ?
           ) SELECT max(depth) FROM up""",
    id,
    MAX_DEPTH,
)

/** The children of the rows of `down`, as `n`, for walks down the tree; the join uses the index `nodes_parent`. */
internal const val CHILDREN: String = "FROM down JOIN nodes n ON n.parent_id = down.id"

/** How many levels the subtree of [id] reaches below it; it stops counting past [MAX_DEPTH]. */
internal fun Session.height(id: Id): Long = long(
    """WITH RECURSIVE down(id, depth) AS (
             SELECT ?1, 0
             UNION ALL SELECT n.id, down.depth + 1 $CHILDREN WHERE down.depth <= ?2
           ) SELECT max(depth) FROM down""",
    id,
    MAX_DEPTH,
)

/** Whether the node or a folder above it is soft-deleted. */
internal fun Session.inTrash(id: Id): Boolean = flag(
    """WITH RECURSIVE up(id) AS (
             SELECT ?
             UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
           ) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)""",
    id,
)

/** Whether the node or something inside it is not deletable. */
internal fun Session.subtreeHasNonDeletable(id: Id): Boolean = flag(
    """WITH RECURSIVE down(id) AS (
             SELECT ?
             UNION SELECT n.id $CHILDREN
           ) SELECT EXISTS (SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)""",
    id,
)

/** The node and everything below it, also what is in the trash. */
internal fun Session.subtreeIds(id: Id): List<Id> = selectIds(
    "id",
    """FROM (WITH RECURSIVE down(id) AS (
             SELECT ?
             UNION SELECT n.id $CHILDREN
           ) SELECT id FROM down)""",
    id,
)
