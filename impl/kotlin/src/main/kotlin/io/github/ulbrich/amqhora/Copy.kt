package io.github.ulbrich.amqhora

// Copies of a file or a folder (SPECIFICATION 2.12). The checks, and their order, follow `spec/Amqhora/Copy.lean`.

/** One node of a copy with its new ID and, for a file with content, its new version's ID. */
private class Copied(val node: Node, val id: Id, val version: Id?)

/** Copies [id] into the folder [into], as [name] or under its own name; returns the copy's ID. */
internal fun Session.copy(id: Id, into: Id, name: String?, now: Long): Id {
    val plan = checkCopy(id, into, name)
    val newIds = plan.associate { it.node.id to it.id }
    for (e in plan) {
        if (e.node.id == id) {
            copyNode(e, into, name ?: e.node.nameOrEmpty, now)
        } else {
            val parent =
                e.node.parent?.let { newIds[it] } ?: throw InternalException("a copied node lost its parent")
            copyNode(e, parent, e.node.nameOrEmpty, now)
        }
    }
    return plan[0].id
}

/** Runs the checks of a copy of [id] into the folder [into], in the order of the specification; returns its plan. */
private fun Session.checkCopy(id: Id, into: Id, name: String?): List<Copied> {
    val n = existing(id)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root cannot be copied")
    val p = existing(into)
    if (p.isFile) throw fail(Code.NOT_A_FOLDER, "node $into is a file")
    // the order of the specification: a node, then its new version's ID
    val plan = ArrayList<Copied>()
    val fresh = ArrayList<Id>()
    for (m in copyPlan(id)) {
        val new = ids.nextId()
        fresh.add(new)
        val version = if (m.head != null) ids.nextId().also { fresh.add(it) } else null
        plan.add(Copied(m, new, version))
    }
    checkFresh(fresh)
    if (name != null) checkName(name)
    for (t in listOf(id, into)) {
        if (inTrash(t)) throw fail(Code.IN_TRASH, "the node or the folder is in the trash")
    }
    val top = plan[0].id
    if (copyNeedsKey(plan)) requireKey()
    keyForName(false, into, n.nameSealed, top)
    val (plain, mac) = if (name != null) name to nameMac(name) else ownName(n)
    if (nameTaken(into, plain, mac, top)) throw fail(Code.NAME_TAKEN, "the name exists in $into")
    if (depth(into) + 1 + planHeight(plan) > MAX_DEPTH) {
        throw fail(Code.NESTED_TOO_DEEP, "the copy would be more than $MAX_DEPTH levels deep")
    }
    return plan
}

/** Whether a copy plan holds a sealed name or a sealed preview, which are sealed again for their copies. */
private fun Session.copyNeedsKey(plan: List<Copied>): Boolean = plan.any { e ->
    e.node.nameSealed ||
        flag(
            "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)",
            e.node.id,
        )
}

/** Writes the copy of one node of a plan into [parent] as [name]: its row, new version, app properties, previews. */
private fun Session.copyNode(e: Copied, parent: Id, name: String, now: Long) {
    val m = e.node
    val (value, mac) = storedName(e.id, name, m.nameSealed)
    execute(
        "INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, " +
            "updated_at, changed_at) SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? " +
            "FROM nodes WHERE id = ?",
        e.id,
        parent,
        value,
        mac,
        now,
        now,
        now,
        m.id,
    )
    val head = m.head
    if (e.version != null && head != null) {
        execute(
            "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) " +
                "SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
            e.version,
            e.id,
            now,
            head,
        )
        execute("UPDATE nodes SET head_version_id = ? WHERE id = ?", e.version, e.id)
    }
    // after the version: a read-only file takes none
    if (!m.isWritable) execute("UPDATE nodes SET is_writable = 0 WHERE id = ?", e.id)
    execute(
        "INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?",
        e.id,
        m.id,
    )
    for (q in previewRows(m.id)) insertPreview(e.id, q.maxPx, q.mediaType, previewImage(q), q.sealed, now)
}

/**
 * What a copy of [id] copies: the node and everything below it that is not soft-deleted, a folder before what is
 * inside it, children by ID. It walks with a stack of its own, not by recursion: a damaged file can hold a tree of
 * any depth, which the depth check rejects only once the plan is made. A node reached twice is a cycle (`CORRUPT`).
 */
private fun Session.copyPlan(id: Id): List<Node> {
    val plan = ArrayList<Node>()
    val seen = HashSet<Id>()
    val todo = ArrayDeque<Id>()
    todo.addLast(id)
    while (todo.isNotEmpty()) {
        val next = todo.removeLast()
        if (!seen.add(next)) throw fail(Code.CORRUPT, "node $next is inside itself")
        plan.add(existing(next))
        val children = selectIds("id", "FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id", next)
        // the first child on top: the plan lists children by ID
        for (c in children.asReversed()) todo.addLast(c)
    }
    return plan
}

/** `ID_TAKEN` if a new ID is in use or two are the same, `HARD_DELETED` if one belonged to a purged node or version. */
private fun Session.checkFresh(fresh: List<Id>) {
    val seen = HashSet<Id>()
    for (id in fresh) {
        if (!seen.add(id)) throw fail(Code.ID_TAKEN, "ID $id is used twice")
    }
    for (id in fresh) {
        if (idUsed(id)) throw fail(Code.ID_TAKEN, "ID $id is in use")
    }
    for (id in fresh) {
        if (idBuried(id)) throw fail(Code.HARD_DELETED, "ID $id belonged to a purged node or version")
    }
}

/** How many levels a copy plan has below its first node: only what is copied counts. */
private fun planHeight(plan: List<Copied>): Long {
    val level = HashMap<Id, Long>()
    level[plan[0].node.id] = 0
    var height = 0L
    for (e in plan.drop(1)) {
        val l = (e.node.parent?.let { level[it] } ?: 0) + 1
        level[e.node.id] = l
        height = maxOf(height, l)
    }
    return height
}
