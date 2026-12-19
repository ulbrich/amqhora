package org.amqhora

// Writing the merged state over this copy, only what differs.

/**
 * The triggers that do not hold halfway through a merge (a new file in a folder in the trash, a version for a
 * read-only file); they come back, unchanged, before the transaction ends.
 */
internal val MERGE_GUARDS =
    listOf(
        "nodes_parent_insert",
        "nodes_parent_update",
        "versions_insert_check",
        "versions_immutable",
        "versions_soft_delete",
        "nodes_head_check",
        "nodes_soft_delete",
        "nodes_hard_delete",
    )

/**
 * The SQL of the triggers [MERGE_GUARDS], to create them again after the merge; `CORRUPT` if one is missing (the schema
 * check on open makes sure every guard is there).
 */
internal fun Session.checkMergeGuards(): List<String> {
    val placeholders = MERGE_GUARDS.joinToString(", ") { "?" }
    val saved =
        rows(
            listOf("sql"),
            "FROM sqlite_schema WHERE type = 'trigger' AND name IN ($placeholders)",
            *MERGE_GUARDS.toTypedArray(),
        ) {
            it.text(0)
        }
    ensure(saved.size == MERGE_GUARDS.size, Code.CORRUPT) {
        "${MERGE_GUARDS.size - saved.size} of the ${MERGE_GUARDS.size} triggers a merge suspends are missing"
    }
    return saved
}

/**
 * Writes [m] over this copy ([a]), only what differs; new content comes from [other] ([b]), whose chunks
 * [checkMergeChunks] checked. [saved] is what [checkMergeGuards] gave.
 */
internal fun Session.applyMerge(m: MergeResult, a: MergeCopy, b: MergeCopy, other: Session, saved: List<String>) {
    for (g in MERGE_GUARDS) conn.exec("DROP TRIGGER IF EXISTS $g")
    mergeContent(m, a, b, other) // first: versions refer to it
    mergeNodeRows(m, a)
    for ((k, v) in m.nodeProperties) {
        val x = a.nodeProperties[k]
        if (x != null && sqliteCompare(x, v) == 0) continue
        execute("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", k.node, k.key, v)
    }
    mergeVersionRows(m, a)
    for (hash in m.droppedBlobs) {
        if (hash in a.blobs) execute("DELETE FROM blobs WHERE hash = ?", hash)
    }
    mergePreviewRows(m, a)
    mergeSignatureRows(m, a)
    for ((k, v) in m.properties) {
        if (a.properties[k] == v) continue
        execute("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", k, v)
    }
    for ((name, e) in m.extensions) {
        if (a.extensions[name] == e) continue
        execute(
            "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
            name,
            e.purpose,
            e.owner,
            e.changedAt,
        )
    }
    for ((id, k) in b.keys) {
        val mine = a.keys[id]
        if (mine != null) {
            // the same wrapping: the larger label by bytes wins, so the result is the same in both directions
            if (compareLabels(k.label, mine.label) > 0) {
                execute("UPDATE encryption_keys SET label = ? WHERE id = ?", k.label, k.id)
            }
            continue
        }
        execute(
            "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) " +
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
            k.id,
            k.keyId,
            k.kdf,
            k.kdfParams,
            k.wrapped,
            k.label,
            k.createdAt,
        )
    }
    mergeTombstoneRows(m, a)
    for (s in saved) conn.exec(s)
}

/**
 * Step 9, content: what only [b] has, copied one chunk at a time and as stored (sealed, and with its compression),
 * from [other] in the read transaction [b] was loaded in, after [checkMergeChunks].
 */
private fun Session.mergeContent(m: MergeResult, a: MergeCopy, b: MergeCopy, other: Session) {
    for ((hash, blob) in b.blobs) {
        if (hash in a.blobs || hash in m.droppedBlobs) continue
        val encryption = if (blob.sealed) CIPHER else null
        execute(
            "INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)",
            hash,
            blob.size,
            blob.compression,
            encryption,
        )
        other.each(CHUNK_COLUMNS, "FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash) { r ->
            val data =
                when (val d = r.value(2)) {
                    is SqlValue.Blob -> d.bytes
                    is SqlValue.Text -> d.bytes
                    else -> throw InternalException("a chunk checked as stored is missing")
                }
            execute(
                "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)",
                hash,
                r.long(0),
                r.long(1),
                data,
            )
        }
    }
}

/**
 * Writes steps 3 and 4: nodes. What moves, is renamed, changes its trash state or goes is first taken out of the
 * unique names (`deleted_at` -1, with the guards off), so no step trips over them.
 */
private fun Session.mergeNodeRows(m: MergeResult, a: MergeCopy) {
    for (n in a.nodes.values) {
        if (n.isRoot) continue
        val f = m.nodes[n.id]
        val moves =
            f == null || f.parent != n.parent || f.name != n.name || f.deletedAt != n.deletedAt || f.sealed != n.sealed
        // out of the unique names until its final row is written
        if (moves) execute("UPDATE nodes SET deleted_at = -1 WHERE id = ?", n.id)
    }
    val depth = HashMap<Id, Int>()
    val added = m.nodes.values.filter { it.id !in a.nodes }
    val keyed = added.map { it to depthOf(m, depth, it.id) }.sortedBy { it.second }
    for ((n, _) in keyed) {
        execute(
            "INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) " +
                "VALUES (?, ?, ?, 'merge', ?, ?, ?, ?, -1)",
            n.id,
            n.parent,
            n.kind.text,
            n.role,
            n.createdAt,
            n.updatedAt,
            n.changedAt,
        )
    }
    for ((id, n) in m.nodes) {
        val x = a.nodes[id]
        if (x != null && n.sameRow(x)) continue
        val (name, mac) = storedMergeName(n)
        execute(
            "UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = ?, keep_copies = ?, is_writable = ?, " +
                "is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? " +
                "WHERE id = ?",
            n.parent,
            name,
            mac,
            n.role,
            n.keep,
            n.writable,
            n.deletable,
            n.changeCount,
            n.createdAt,
            n.updatedAt,
            n.changedAt,
            n.deletedAt,
            id,
        )
    }
    for (id in a.nodes.keys) {
        if (id !in m.nodes) execute("DELETE FROM nodes WHERE id = ?", id)
    }
}

/**
 * The `name` and `name_mac` to store: the row's own if the name did not change, else sealed anew or plain; `LOCKED`
 * if it must be sealed anew without the data key.
 */
private fun Session.storedMergeName(n: MNode): Pair<SqlValue, ByteArray?> {
    val stored = n.storedName
    val same =
        when {
            stored is SqlValue.Text -> !n.sealed && stored.bytes.contentEquals(utf8OrNull(n.name))
            stored is SqlValue.Blob && n.sealed -> {
                val plain = runCatching { open(nameContext(n.id), stored.bytes) }.getOrNull()
                plain != null && plain.contentEquals(utf8OrNull(n.name))
            }
            else -> false
        }
    if (same) return stored to n.storedMac
    // a damaged copy: sealed names in a container without keys
    ensure(key != null || !n.sealed, Code.LOCKED) { "the container is locked" }
    return storedName(n.id, n.name, n.sealed)
}

/**
 * Writes steps 5 to 8: versions and heads. A version string that changes or goes first becomes one no final string
 * can be (two numbers), so the unique strings hold; then new versions, parents first; then the changes; then what
 * goes.
 */
private fun Session.mergeVersionRows(m: MergeResult, a: MergeCopy) {
    // two-part strings are never generated, but a damaged copy may hold some
    val stored = HashSet<String>()
    for (v in a.versions.values) stored.add(v.version)
    for (v in m.versions.values) stored.add(v.version)
    var temporary = 0
    for (v in a.versions.values) {
        val f = m.versions[v.id]
        if (f == null || f.version != v.version) {
            temporary++
            while ("1.$temporary" in stored) temporary++
            execute("UPDATE versions SET version = ? WHERE id = ?", "1.$temporary", v.id)
        }
    }
    val added =
        m.versions.values
            .filter { it.id !in a.versions }
            .sortedWith { x, y -> compareKeys(x.createdAt, x.id, y.createdAt, y.id) }
    for (v in added) {
        execute(
            "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, " +
                "created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
            v.id,
            v.node,
            v.version,
            v.hash,
            v.mediaType,
            v.rawComment,
            v.rawCreatedBy,
            v.createdAt,
            v.deletedAt,
        )
    }
    for ((id, v) in m.versions) {
        val x = a.versions[id]
        if (x != null && v.sameRow(x)) continue
        execute(
            "UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, created_by = ?, " +
                "deleted_at = ? WHERE id = ?",
            v.parent,
            v.version,
            v.hash,
            v.rawComment,
            v.rawCreatedBy,
            v.deletedAt,
            id,
        )
    }
    for ((id, n) in m.nodes) {
        val old = a.nodes[id]?.head
        if (n.isFile && n.head != old) execute("UPDATE nodes SET head_version_id = ? WHERE id = ?", n.head, id)
    }
    val gone = a.versions.keys.filter { it !in m.versions }
    for (id in gone) execute("UPDATE versions SET parent_id = NULL WHERE id = ?", id)
    for (id in gone) execute("DELETE FROM versions WHERE id = ?", id)
}

/** Writes step 9, previews: what differs from this copy's; previews of sealed content are sealed. */
private fun Session.mergePreviewRows(m: MergeResult, a: MergeCopy) {
    val keep = HashSet<PreviewKey>()
    for (p in m.previews) {
        val k = PreviewKey(p.node, p.maxPx)
        keep.add(k)
        if (k in a.previews && p.side == Side.A && p.sealed == p.rawSealed) continue
        var data = p.rawData
        var encryption: String? = null
        if (p.sealed) {
            encryption = CIPHER
            if (!p.rawSealed) data = sealPlanned(previewContext(p.node, p.maxPx), p.image)
        }
        execute(
            "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) " +
                "VALUES (?, ?, ?, ?, ?, ?)",
            p.node,
            p.maxPx,
            p.mediaType,
            encryption,
            data,
            p.createdAt,
        )
    }
    for (k in a.previews.keys) {
        if (k !in keep) execute("DELETE FROM previews WHERE node_id = ? AND max_px = ?", k.node, k.maxPx)
    }
}

private fun Session.mergeSignatureRows(m: MergeResult, a: MergeCopy) {
    for (id in a.signatures.keys) {
        if (id !in m.signatures) execute("DELETE FROM signatures WHERE id = ?", id)
    }
    for ((id, g) in m.signatures) {
        if (g.side == Side.A) continue
        // this copy's row of the same signature
        if (id in a.signatures) execute("DELETE FROM signatures WHERE id = ?", id)
        execute(
            "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, " +
                "created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            id,
            g.scope,
            g.version,
            g.scheme,
            g.signer,
            g.publicKey,
            g.rawPayload,
            g.signature,
            g.createdAt,
        )
    }
}

/**
 * Writes step 2, tombstones: those this copy does not have as they are. Removing nodes and versions above wrote
 * tombstones too (a trigger), possibly with a temporary version string; those are written again here.
 */
private fun Session.mergeTombstoneRows(m: MergeResult, a: MergeCopy) {
    for (t in m.tombstones) {
        if (t.node == null && t.id in a.nodeTombstones) continue
        if (t.node != null && a.versionTombstones[t.id] == t) continue
        val kind = if (t.node == null) "node" else "version"
        val version = if (t.node == null) null else t.version
        execute(
            "INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)",
            t.id,
            kind,
            t.node,
            version,
        )
    }
}

/**
 * The depth of a merged node: 0 for the root, a parent that is gone counts as one level. It climbs with a loop, not
 * by recursion, and remembers every depth it finds.
 */
private fun depthOf(m: MergeResult, depth: HashMap<Id, Int>, id: Id): Int {
    val chain = ArrayList<Id>()
    var at = id
    var d: Int
    while (true) {
        val known = depth[at]
        if (known != null) {
            d = known
            break
        }
        chain.add(at)
        val p = m.nodes[at]?.parent
        if (p == null) {
            chain.removeAt(chain.size - 1)
            depth[at] = 0
            d = 0
            break
        }
        if (p in m.nodes && chain.size <= m.nodes.size) {
            at = p
        } else {
            d = 0 // its parent is gone: the top counts as level 1
            break
        }
    }
    for (x in chain.reversed()) {
        d++
        depth[x] = d
    }
    return depth[id] ?: d
}

/** The order of two key labels: none (or not text, which only a damaged file holds) first, then by their bytes. */
private fun compareLabels(x: SqlValue, y: SqlValue): Int {
    fun hasBytes(v: SqlValue) = v is SqlValue.Text || v is SqlValue.Blob
    val c = hasBytes(x).compareTo(hasBytes(y))
    return if (c != 0) c else compareBytes(bytesOf(x), bytesOf(y))
}
