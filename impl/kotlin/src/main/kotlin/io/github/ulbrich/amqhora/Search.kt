package io.github.ulbrich.amqhora

import java.sql.SQLException

// Full-text search (README, "The search index"): the derived FTS5 table cache_search.

/** The longest query, in bytes of UTF-8. */
private const val MAX_QUERY_BYTES = 4096

/** The largest content that is indexed. */
private const val MAX_INDEXED_CONTENT = 16L shl 20

/** SQLite's primary result code of a plain error, which FTS5 gives for a query it refuses. */
private const val SQLITE_ERROR = 1

/** The definition of cache_search, exactly; a table of that name with other SQL is dropped and built again. */
internal const val SEARCH_DDL =
    "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " +
        "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')"

/** The tables FTS5 keeps for cache_search. */
private val SEARCH_SHADOW_TABLES =
    listOf(
        "cache_search_data",
        "cache_search_idx",
        "cache_search_content",
        "cache_search_docsize",
        "cache_search_config",
    )

/**
 * One node a search found.
 *
 * @property node The node.
 * @property version The file's current version; `null` for folders and files without content.
 * @property path As in the view `live_nodes`: names from the root, a sealed name as `{32 hex digits}`.
 * @property snippet The best-matching part of a column, the match in `[` and `]`.
 */
public class SearchHit internal constructor(
    public val node: Id,
    public val version: Id?,
    public val path: String,
    public val snippet: String,
) {
    private fun parts(): List<Any?> = listOf(node, version, path, snippet)

    override fun equals(other: Any?): Boolean = this === other || other is SearchHit && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    override fun toString(): String = describe(
        "SearchHit",
        "node" to node,
        "version" to version,
        "path" to path,
        "snippet" to snippet,
    )
}

/**
 * Full-text search over names, the node properties [PROPERTY_TITLE], [PROPERTY_DESCRIPTION], [PROPERTY_PURPOSE] and
 * [PROPERTY_TAGS], and the content of text files, reached through [Container.search].
 *
 * The index is the derived table `cache_search`, an FTS5 table any tool can query. The library keeps nothing up to
 * date while writing: a search first brings the index up to date. Sealed names and content, and nodes in the trash,
 * are never indexed. The index is plain text in the file: share a container with [Maintenance.cleanCopy], which
 * leaves it out.
 *
 * The library reads an existing index only if it made or refreshed it on its own connection and no other connection
 * has committed since (`PRAGMA data_version`); otherwise it drops it and builds it again, so a damaged index in a
 * file someone else wrote is never read. This matters here more than elsewhere: sqlite-jdbc cannot set
 * `SQLITE_DBCONFIG_DEFENSIVE`, so FTS5's shadow tables can be written with plain SQL.
 */
public class Search internal constructor(private val container: Container) {
    /**
     * The nodes that match [query], FTS5's `MATCH` syntax (terms, "phrases", `AND`, `OR`, `NOT`, `prefix*`, column
     * filters), best first (FTS5's rank, then node ID), at most [limit] (1 to [MAX_SEARCH_LIMIT]) of them. It first
     * brings the index up to date, in the same transaction. `INVALID_QUERY` for an empty query (or only spaces), one
     * over 4,096 bytes or not valid Unicode, a limit out of range, or a query FTS5 refuses.
     */
    @JvmOverloads
    public fun query(query: String, limit: Int = DEFAULT_SEARCH_LIMIT): List<SearchHit> {
        val q = utf8OrNull(query)
        if (q == null || query.trim(' ').isEmpty() || q.size > MAX_QUERY_BYTES) {
            throw fail(Code.INVALID_QUERY, "a query has 1 to $MAX_QUERY_BYTES bytes of Unicode and is not blank")
        }
        if (limit !in 1..MAX_SEARCH_LIMIT) {
            throw fail(Code.INVALID_QUERY, "the limit $limit is not between 1 and $MAX_SEARCH_LIMIT")
        }
        return container.locked { s -> s.refreshSearch { it.searchHits(query, limit) } }
    }

    /** Brings the index up to date, creating it if needed. [query] does this by itself. */
    public fun refresh() {
        container.locked { s -> s.refreshSearch {} }
    }

    /** Removes the index from the file; the next search builds it again. */
    public fun drop() {
        container.locked { s ->
            s.searchTrusted = false
            s.write { it.dropSearch() }
        }
    }
}

/** The hits of a query on an up-to-date index; a query FTS5 refuses is `INVALID_QUERY`. */
private fun Session.searchHits(query: String, limit: Int): List<SearchHit> {
    val cols = listOf("h.node_id", "h.version_id", "l.path", "h.snip")
    val sql =
        typedQuery(
            cols,
            "FROM (SELECT node_id, version_id, snippet(cache_search, -1, '[', ']', '…', 10) AS snip, rank AS r " +
                "FROM cache_search WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?) h " +
                "JOIN live_nodes l ON l.id = h.node_id ORDER BY h.r, h.node_id",
        )
    val hits = ArrayList<SearchHit>()
    // not a cached statement: sqlite-jdbc leaves one that failed unusable, and a refused query fails
    conn.prepareStatement(sql).use { st ->
        st.bindAll(arrayOf<Any?>(query, limit))
        try {
            st.eachRow(cols.size) { r ->
                val path = decodeUtf8Lossy(bytesOf(r.value(2)))
                hits.add(SearchHit(r.id(0), r.idOrNull(1), path, decodeUtf8Lossy(bytesOf(r.value(3)))))
            }
        } catch (e: SQLException) {
            if (e.errorCode and 0xff == SQLITE_ERROR) throw fail(Code.INVALID_QUERY, e.message ?: "")
            throw e
        }
    }
    return hits
}

/** Drops cache_search and any of its shadow tables left behind. */
private fun Session.dropSearch() {
    conn.exec("DROP TABLE IF EXISTS cache_search")
    for (t in SEARCH_SHADOW_TABLES) conn.exec("DROP TABLE IF EXISTS $t")
}

/**
 * Brings cache_search up to date, then runs [then], all in one write transaction, so that no other connection can
 * write the index in between. An index the library did not make or refresh on this connection, with other SQL, or
 * that another connection may have written since (`PRAGMA data_version`, read under the write lock), is not trusted:
 * it is dropped and built from scratch, so a damaged table in someone else's file is never read.
 */
internal fun <T> Session.refreshSearch(then: (Session) -> T): T {
    val wasTrusted = searchTrusted
    searchTrusted = false
    var version = 0L
    val result =
        write { s ->
            version = s.long("PRAGMA data_version")
            val ddl = s.row(listOf("sql"), "FROM sqlite_schema WHERE name = 'cache_search'") { it.value(0) }
            val sameDdl = ddl is SqlValue.Text && decodeUtf8OrNull(ddl.bytes) == SEARCH_DDL
            val trusted = wasTrusted && version == searchDataVersion && sameDdl
            if (!trusted) {
                s.dropSearch()
                s.conn.exec(SEARCH_DDL)
            }
            s.updateSearch(trusted)
            then(s)
        }
    // commits of this connection do not change data_version
    searchDataVersion = version
    searchTrusted = true
    return result
}

/** One row of cache_search, without content. */
private data class SearchDoc(
    val version: Id?,
    val name: String,
    val title: String,
    val description: String,
    val purpose: String,
    val tags: String,
) {
    fun sameRow(o: SearchDoc): Boolean = this == o
}

/** Writes the rows that differ from what should be indexed; with [incremental] false the table is empty. */
private fun Session.updateSearch(incremental: Boolean) {
    val want = searchDocs()
    val have = HashMap<Id, Pair<Long, SearchDoc>>()
    val extra = ArrayList<Long>()
    if (incremental) {
        val cols = listOf("rowid", "node_id", "version_id", "name", "title", "description", "purpose", "tags")
        each(cols, "FROM cache_search") { r ->
            val rowid = r.long(0)
            val id = (r.value(1) as? SqlValue.Blob)?.let { Id.fromBytesOrNull(it.bytes) }
            val version = (r.value(2) as? SqlValue.Blob)?.let { Id.fromBytesOrNull(it.bytes) }
            if (id == null || id in have || id !in want) {
                extra.add(rowid)
            } else {
                fun t(i: Int) = decodeUtf8OrNull(bytesOf(r.value(i))) ?: ""
                have[id] = rowid to SearchDoc(version, t(3), t(4), t(5), t(6), t(7))
            }
        }
    }
    for (rowid in extra) execute("DELETE FROM cache_search WHERE rowid = ?", rowid)
    for ((id, d) in want) {
        val old = have[id]
        if (old != null && old.second.sameRow(d)) continue
        if (old != null && old.second.version == d.version) {
            execute(
                "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ? WHERE rowid = ?",
                d.name,
                d.title,
                d.description,
                d.purpose,
                d.tags,
                old.first,
            )
            continue
        }
        val content = searchContent(d.version)
        if (old != null) {
            execute(
                "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ?, content = ?, " +
                    "version_id = ? WHERE rowid = ?",
                d.name,
                d.title,
                d.description,
                d.purpose,
                d.tags,
                content,
                d.version,
                old.first,
            )
            continue
        }
        execute(
            "INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, version_id) " +
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            d.name,
            d.title,
            d.description,
            d.purpose,
            d.tags,
            content,
            id,
            d.version,
        )
    }
}

/** What should be indexed, without content, by node ID: every node outside the trash, not the root, with a plain name. */
private fun Session.searchDocs(): java.util.TreeMap<Id, SearchDoc> {
    fun prop(key: String) =
        "(SELECT value FROM node_properties WHERE node_id = l.id AND key = '$key' AND typeof(value) = 'text')"
    val cols =
        listOf(
            "l.id",
            "l.name",
            "l.head_version_id",
            prop(PROPERTY_TITLE),
            prop(PROPERTY_DESCRIPTION),
            prop(PROPERTY_PURPOSE),
            prop(PROPERTY_TAGS),
        )
    val docs = java.util.TreeMap<Id, SearchDoc>()
    each(cols, "FROM live_nodes l WHERE l.type <> 'root' AND typeof(l.name) = 'text'") { r ->
        // a property that is not UTF-8 is left out
        fun p(i: Int) = (r.value(i) as? SqlValue.Text)?.let { decodeUtf8OrNull(it.bytes) } ?: ""
        docs[r.id(0)] = SearchDoc(r.idOrNull(2), r.text(1), p(3), p(4), p(5), p(6))
    }
    return docs
}

/**
 * The indexed content of a version: its content if it is plain text of at most 16 MiB in valid UTF-8 with a textual
 * media type, else empty.
 */
private fun Session.searchContent(version: Id?): String {
    if (version == null) return ""
    val v = version(version)
    if (v.sealed || v.size > MAX_INDEXED_CONTENT || !isTextualMediaType(v.mediaType)) return ""
    return decodeUtf8OrNull(readBlob(v)) ?: ""
}

/** Whether content of this media type is indexed: `text/…`, JSON, XML, YAML, JavaScript, TOML, or `…+json`, `…+xml`. */
internal fun isTextualMediaType(mediaType: String): Boolean {
    val t = mediaType.substringBefore(';').trim(' ', '\t').lowercase(java.util.Locale.ROOT)
    return when (t) {
        "application/json", "application/xml", "application/yaml", "application/javascript", "application/toml" -> true
        else -> t.startsWith("text/") || t.endsWith("+json") || t.endsWith("+xml")
    }
}
