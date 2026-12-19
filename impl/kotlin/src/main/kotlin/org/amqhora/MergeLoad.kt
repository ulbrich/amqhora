package org.amqhora

// Reading one copy for a merge, inside a transaction the caller runs.

/** Reads this copy with its key, inside a transaction the caller runs. */
internal fun Session.loadMergeCopy(): MergeCopy {
    val m = MergeCopy()
    loadNodes(m)
    loadVersions(m)
    loadTombstones(m)
    loadBlobs(m)
    loadPreviews(m)
    loadSignatures(m)
    loadProperties(m)
    return m
}

private fun Session.loadNodes(m: MergeCopy) {
    val cols =
        listOf(
            "id",
            "parent_id",
            "type",
            "name",
            "name_mac",
            "role",
            "head_version_id",
            "is_writable",
            "is_deletable",
            "keep_copies",
            "change_count",
            "created_at",
            "updated_at",
            "changed_at",
            "deleted_at",
        )
    rows(cols, "FROM nodes") { r ->
        val id = r.id(0)
        val kind = Kind.parse(r.text(2))
        val parent = r.idOrNull(1)
        val head = r.idOrNull(6)
        checkNodeRow(kind, parent, r.value(3), r.value(4), head, r.longOrNull(9), r.longOrNull(14))
        val (name, sealed) = openName(id, r.value(3))
        val n =
            MNode(
                id = id,
                parent = parent,
                kind = kind,
                name = name ?: "",
                sealed = sealed,
                head = head,
                writable = r.bool(7),
                deletable = r.bool(8),
                keep = r.longOrNull(9),
                changeCount = r.long(10),
                createdAt = r.long(11),
                updatedAt = r.long(12),
                changedAt = r.long(13),
                deletedAt = r.longOrNull(14),
                storedName = r.value(3),
                storedMac =
                    when (val mac = r.value(4)) {
                        is SqlValue.Text -> mac.bytes
                        is SqlValue.Blob -> mac.bytes
                        else -> null
                    },
                role = r.value(5),
            )
        m.nodes[id] = n
    }
}

private fun Session.loadVersions(m: MergeCopy) {
    val cols =
        listOf(
            "v.id",
            "v.node_id",
            "v.parent_id",
            "v.version",
            "v.blob_hash",
            "v.media_type",
            "v.comment",
            "v.created_by",
            "v.created_at",
            "v.deleted_at",
            "b.size",
            "b.encryption",
        )
    rows(cols, "FROM versions v JOIN blobs b ON b.hash = v.blob_hash") { r ->
        val id = r.id(0)
        checkVersionRow(r.text(3), r.text(5), r.value(6), r.value(7))
        val comment = openText(versionContext("comment", id), r.value(6)).first
        val createdBy = openText(versionContext("created_by", id), r.value(7)).first
        m.versions[id] =
            MVersion(
                id = id,
                node = r.id(1),
                parent = r.idOrNull(2),
                version = r.text(3),
                hash = r.hash(4),
                size = nonNegative(r.long(10), "a content size"),
                mediaType = r.text(5),
                comment = comment ?: "",
                createdBy = createdBy ?: "",
                rawComment = r.value(6),
                rawCreatedBy = r.value(7),
                createdAt = r.long(8),
                deletedAt = r.longOrNull(9),
                sealed = r.sealed(11),
            )
    }
}

private fun Session.loadTombstones(m: MergeCopy) {
    val cols = listOf("id", "kind", "node_id", "version")
    rows(cols, "FROM tombstones") { r ->
        val id = r.id(0)
        checkTombstoneRow(r.text(1), r.value(2), r.value(3))
        if (r.text(1) == "node") {
            m.nodeTombstones.add(id)
        } else {
            m.versionTombstones[id] = MTombstone(id, r.idOrNull(2), r.textOrNull(3) ?: "")
        }
    }
}

private fun Session.loadBlobs(m: MergeCopy) {
    val cols = listOf("hash", "size", "compression", "encryption")
    rows(cols, "FROM blobs") { r ->
        r.compressed(2)
        m.blobs[r.hash(0)] = MBlob(nonNegative(r.long(1), "a content size"), r.value(2), r.sealed(3))
    }
}

private fun Session.loadPreviews(m: MergeCopy) {
    val cols = listOf("node_id", "max_px", "media_type", "encryption", "data", "created_at")
    rows(cols, "FROM previews") { r ->
        val node = r.id(0)
        val maxPx = r.long(1)
        checkPreviewRow(maxPx, r.text(2))
        val sealed = r.sealed(3)
        val raw = r.blob(4)
        val image = if (sealed) open(previewContext(node, maxPx), raw) else raw
        m.previews[PreviewKey(node, maxPx)] =
            MPreview(node, maxPx, r.text(2), image, r.long(5), sealed, Side.A, raw, sealed)
    }
}

private fun Session.loadSignatures(m: MergeCopy) {
    val cols =
        listOf("id", "scope", "version_id", "scheme", "signer", "public_key", "payload", "signature", "created_at")
    rows(cols, "FROM signatures") { r ->
        checkSignatureRow(
            r.text(1),
            r.idOrNull(2),
            Scheme.parse(r.text(3)),
            r.blobOrNull(5),
            r.blob(7),
            r.value(4),
        )
        val raw = bytesOf(r.value(6))
        // otherwise it matches no version: the merge removes it (unsigned)
        val payload = if (decodeUtf8OrNull(raw) != null) raw else null
        m.signatures[r.id(0)] =
            MSignature(
                version = r.idOrNull(2),
                payload = payload,
                scope = r.text(1),
                scheme = r.text(3),
                signer = r.value(4),
                publicKey = r.value(5),
                rawPayload = raw,
                signature = bytesOf(r.value(7)),
                createdAt = r.long(8),
                side = Side.A,
            )
    }
}

/** The app properties of the container and of nodes, the register of extension tables and the key wrappings. */
private fun Session.loadProperties(m: MergeCopy) {
    val pairs = listOf("key", "value")
    rows(pairs, "FROM container_properties") { r ->
        checkPropertyRow(r.text(0), r.value(1))
        m.properties[r.text(0)] = r.text(1)
    }
    val cols = listOf("node_id", "key", "value")
    rows(cols, "FROM node_properties") { r ->
        checkPropertyRow(r.text(1), r.value(2))
        m.nodeProperties[PropertyKey(r.id(0), r.text(1))] = r.value(2)
    }
    rows(listOf("name", "purpose", "owner", "changed_at"), "FROM extension_tables") { r ->
        checkExtensionRow(r.text(0), r.text(1), r.textOrNull(2))
        m.extensions[r.text(0)] = MExtension(r.text(1), r.textOrNull(2), r.long(3))
    }
    val keyCols = listOf("id", "key_id", "kdf", "kdf_params", "wrapped_key", "label", "created_at")
    rows(keyCols, "FROM encryption_keys") { r ->
        r.id(0)
        checkKeyRow(r.blob(1), Kdf.parse(r.text(2)), r.value(3), r.value(5))
        m.keys[r.id(0)] = MKey(r.value(0), r.value(1), r.value(2), r.value(3), r.value(4), r.value(5), r.value(6))
    }
}
