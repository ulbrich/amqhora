package org.amqhora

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

// Every operation that changes the tree is a check function, which only reads, and an apply function, which only
// writes. The check function runs the checks in the order of SPECIFICATION 3.3, one per line, and returns what the
// apply function needs (`null` if the operation changes nothing); the apply function draws random bytes and seals.

/** The node with this ID, or `null`. */
internal fun Session.nodeOrNull(id: Id): Node? = nodes("WHERE id = ?", id).firstOrNull()

/** The parent of [n] if it is not the root, else `null`. */
private val Node.parentUnlessRoot: Id? get() = parent?.takeUnless { isRoot }

/** A new folder or file, checked by [checkCreate]. */
internal class CreatePlan(val kind: Kind, val parent: Id, val name: String, val sealed: Boolean, val id: Id)

/** The checks of `create_folder` and `create_file`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkCreate(kind: Kind, parent: Id, name: String, sealed: Boolean, id: Id): CreatePlan {
    checkNewId(id) // ID_TAKEN, HARD_DELETED
    ensure(isValidName(name), Code.INVALID_NAME) { "invalid name" }
    val p = need(nodeOrNull(parent), Code.NOT_FOUND) { "no node $parent" }
    ensure(!p.isFile, Code.NOT_A_FOLDER) { "node $parent is a file" }
    ensure(!inTrash(parent), Code.IN_TRASH) { "the parent is in the trash" }
    if (keyNeededForName(sealed, parent, sealed, id)) requireKey() // NOT_ENCRYPTED, LOCKED
    ensure(!nameTaken(parent, name, nameMac(name), id), Code.NAME_TAKEN) { "the name exists in $parent" }
    ensure(depth(parent) + 1 <= MAX_DEPTH, Code.NESTED_TOO_DEEP) { "more than $MAX_DEPTH levels deep" }
    return CreatePlan(kind, parent, name, sealed, id)
}

internal fun Session.applyCreate(p: CreatePlan, now: Long) {
    val (value, mac) = storedName(p.id, p.name, p.sealed)
    // the schema requires 0 for folders
    val keep = if (p.kind == Kind.FILE) DEFAULT_KEEP_COPIES else 0L
    execute(
        "INSERT INTO nodes (id, parent_id, type, name, name_mac, keep_copies, created_at, updated_at, changed_at) " +
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        p.id,
        p.parent,
        p.kind.text,
        value,
        mac,
        keep,
        now,
        now,
        now,
    )
}

/** Creating a folder or file inside the caller's write transaction: [checkCreate], then [applyCreate]. */
internal fun Session.createBody(kind: Kind, parent: Id, name: String, sealed: Boolean, id: Id, now: Long) {
    applyCreate(checkCreate(kind, parent, name, sealed, id), now)
}

/**
 * A node that moves into a folder or gets a new name, or both, checked by [checkRename], [checkMove] or
 * [checkMoveAs]: [into] is `null` if it stays where it is, [name] `null` if it keeps its stored name.
 */
internal class MovePlan(val id: Id, val into: Id?, val name: String?, val sealed: Boolean)

/** The checks of `rename`, in the order of SPECIFICATION 3.3; `null` for the name the node has. */
internal fun Session.checkRename(id: Id, name: String): MovePlan? {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    val parent = need(n.parentUnlessRoot, Code.IS_ROOT) { "the root has no name" }
    ensure(isValidName(name), Code.INVALID_NAME) { "invalid name" }
    // a sealed name is sealed again
    if ((n.nameSealed || !n.isDeleted) && keyNeededForName(n.nameSealed, parent, n.nameSealed, id)) {
        requireKey() // NOT_ENCRYPTED, LOCKED
    }
    ensure(n.isDeleted || !nameTaken(parent, name, nameMac(name), id), Code.NAME_TAKEN) { "the name exists" }
    return if (n.name == name) null else MovePlan(id, null, name, n.nameSealed)
}

/** The checks of `move`, in the order of SPECIFICATION 3.3; `null` for the folder the node is in. */
internal fun Session.checkMove(id: Id, into: Id): MovePlan? {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    val parent = need(n.parentUnlessRoot, Code.IS_ROOT) { "the root cannot be moved" }
    val target = need(nodeOrNull(into), Code.NOT_FOUND) { "no node $into" }
    ensure(!target.isFile, Code.NOT_A_FOLDER) { "node $into is a file" }
    ensure(!isAncestorOrSelf(id, into), Code.CYCLE) { "a folder cannot move into itself" }
    ensure(!inTrash(into), Code.IN_TRASH) { "the target folder is in the trash" }
    if (!n.isDeleted && keyNeededForName(false, into, n.nameSealed, id)) requireKey() // NOT_ENCRYPTED, LOCKED
    ensure(n.isDeleted || !ownNameTaken(n, into), Code.NAME_TAKEN) { "the name of $id exists in $into" }
    ensure(depth(into) + 1 + height(id) <= MAX_DEPTH, Code.NESTED_TOO_DEEP) { "more than $MAX_DEPTH levels deep" }
    return if (parent == into) null else MovePlan(id, into, null, n.nameSealed)
}

/**
 * The checks of `move_as`, in the order of SPECIFICATION 3.3: those of [checkMove] with [checkRename]'s name checks
 * after the target's lookup; `NAME_TAKEN` is about the new name in [into]. Staying in the folder is a rename, which a
 * folder in the trash allows. `null` if the node stays where it is under the name it has.
 */
internal fun Session.checkMoveAs(id: Id, into: Id, name: String): MovePlan? {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    val parent = need(n.parentUnlessRoot, Code.IS_ROOT) { "the root cannot be moved" }
    val target = need(nodeOrNull(into), Code.NOT_FOUND) { "no node $into" }
    ensure(!target.isFile, Code.NOT_A_FOLDER) { "node $into is a file" }
    ensure(isValidName(name), Code.INVALID_NAME) { "invalid name" }
    ensure(!isAncestorOrSelf(id, into), Code.CYCLE) { "a folder cannot move into itself" }
    val stays = parent == into
    ensure(stays || !inTrash(into), Code.IN_TRASH) { "the target folder is in the trash" }
    // a sealed name is sealed again
    if ((n.nameSealed || !n.isDeleted) && keyNeededForName(n.nameSealed, into, n.nameSealed, id)) {
        requireKey() // NOT_ENCRYPTED, LOCKED
    }
    ensure(n.isDeleted || !nameTaken(into, name, nameMac(name), id), Code.NAME_TAKEN) { "the name exists in $into" }
    ensure(depth(into) + 1 + height(id) <= MAX_DEPTH, Code.NESTED_TOO_DEEP) { "more than $MAX_DEPTH levels deep" }
    // the same name keeps its stored form: a sealed one is not sealed anew
    val newName = name.takeUnless { n.name == name }
    if (stays && newName == null) return null
    return MovePlan(id, into.takeUnless { stays }, newName, n.nameSealed)
}

internal fun Session.applyMove(p: MovePlan, now: Long) {
    val name = p.name
    if (name == null) {
        modify(p.id, "parent_id = ?, changed_at = ?", p.into, now)
        return
    }
    val (value, mac) = storedName(p.id, name, p.sealed)
    // the trigger nodes_parent_update runs whenever parent_id is set, also to the same folder, and refuses one in
    // the trash
    if (p.into == null) {
        modify(p.id, "name = ?, name_mac = ?, changed_at = ?", value, mac, now)
    } else {
        modify(p.id, "parent_id = ?, name = ?, name_mac = ?, changed_at = ?", p.into, value, mac, now)
    }
}

/** The role of a node (`nodes.role`); `null` without one, `CORRUPT` if it is not UTF-8. */
internal fun Session.role(id: Id): String? {
    existing(id)
    return row(listOf("role"), "FROM nodes WHERE id = ?", id) { it.textOrNull(0) }
}

/** The checks of `soft_delete`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkSoftDelete(id: Id) {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    ensure(!n.isRoot, Code.IS_ROOT) { "the root cannot be deleted" }
    ensure(!n.isDeleted, Code.IN_TRASH) { "already in the trash" }
    ensure(!subtreeHasNonDeletable(id), Code.NOT_DELETABLE) { "the node or something inside it is not deletable" }
}

internal fun Session.applySoftDelete(id: Id, now: Long) {
    modify(id, "deleted_at = ?, changed_at = ?", now, now)
}

/** A node that leaves the trash, checked by [checkRestore]: under [name], or its own name if `null`. */
internal class RestorePlan(val id: Id, val name: String?, val sealed: Boolean)

/** The checks of `restore`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkRestore(id: Id, newName: String?): RestorePlan {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    val parent = need(n.parentUnlessRoot, Code.IS_ROOT) { "the root is never in the trash" }
    ensure(n.isDeleted, Code.NOT_IN_TRASH) { "not soft-deleted" }
    // the stored name is valid; a sealed one reads as empty while locked
    ensure(newName == null || isValidName(newName), Code.INVALID_NAME) { "invalid name" }
    // a new name of a sealed node is sealed
    if (keyNeededForName(newName != null && n.nameSealed, parent, n.nameSealed, id)) requireKey() // NOT_ENC., LOCKED
    val (plain, mac) = if (newName != null) newName to nameMac(newName) else ownName(n)
    ensure(!nameTaken(parent, plain, mac, id), Code.NAME_TAKEN) { "the name exists in $parent" }
    return RestorePlan(id, newName, n.nameSealed)
}

internal fun Session.applyRestore(p: RestorePlan, now: Long) {
    if (p.name == null) {
        modify(p.id, "deleted_at = NULL, changed_at = ?", now)
    } else {
        val (value, mac) = storedName(p.id, p.name, p.sealed)
        modify(p.id, "name = ?, name_mac = ?, deleted_at = NULL, changed_at = ?", value, mac, now)
    }
}

/** The checks of `purge`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkPurge(id: Id) {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    ensure(!n.isRoot, Code.IS_ROOT) { "the root cannot be deleted" }
    ensure(!subtreeHasNonDeletable(id), Code.NOT_DELETABLE) { "the node or something inside it is not deletable" }
}

internal fun Session.applyPurge(id: Id) {
    execute("DELETE FROM nodes WHERE id = ?", id)
}

/** The checks of `set_deletable`, in the order of SPECIFICATION 3.3; whether it changes the node. */
internal fun Session.checkSetDeletable(id: Id, deletable: Boolean): Boolean {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    ensure(!n.isRoot, Code.IS_ROOT) { "the root has no flags" }
    return n.isDeletable != deletable
}

internal fun Session.applySetDeletable(id: Id, deletable: Boolean, now: Long) {
    modify(id, "is_deletable = ?, changed_at = ?", deletable, now)
}

/** The checks of `set_writable`, in the order of SPECIFICATION 3.3; whether it changes the file. */
internal fun Session.checkSetWritable(id: Id, writable: Boolean): Boolean {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    ensure(!n.isRoot, Code.IS_ROOT) { "the root has no flags" }
    ensure(n.isFile, Code.NOT_A_FILE) { "node $id is not a file" }
    return n.isWritable != writable
}

internal fun Session.applySetWritable(id: Id, writable: Boolean, now: Long) {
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
 * Whether the key is needed to seal a name ([seal]), or to compare a name that is sealed (or not, [sealed]) with the
 * names in [parent]: when one there, other than [except] and not soft-deleted, is of the other kind.
 */
internal fun Session.keyNeededForName(seal: Boolean, parent: Id, sealed: Boolean, except: Id): Boolean = seal ||
    flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " +
            "AND (typeof(name) = 'blob') <> ?)",
        parent,
        except,
        sealed,
    )

/** Whether the current name of [n] is taken in [parent] ([nameTaken]). */
internal fun Session.ownNameTaken(n: Node, parent: Id): Boolean {
    val (plain, mac) = ownName(n)
    return nameTaken(parent, plain, mac, n.id)
}

/**
 * The `name` and `name_mac` columns of a node's name, in the writes of an operation: its checks made sure the name is
 * valid and, if it is sealed, the container unlocked.
 */
internal fun Session.storedName(id: Id, name: String, sealed: Boolean): Pair<SqlValue, ByteArray?> {
    if (!sealed) return SqlValue.text(name) to null
    val key = plannedKey()
    val bytes = utf8OrNull(name) ?: throw InternalException("a checked name is not valid UTF-8")
    return SqlValue.Blob(sealFor(key, nameContext(id), bytes)) to key.nameMac(bytes)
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
