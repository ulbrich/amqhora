package io.github.ulbrich.amqhora

import java.sql.DriverManager

/** The schema version this library writes and reads (`PRAGMA user_version`). */
public const val SCHEMA_VERSION: Long = 1

/** A copy of `schema/amqhora-1.sql`, kept in step by `scripts/schema-sync.sh`. */
internal val SCHEMA_SQL: String by lazy {
    val stream =
        Container::class.java.getResourceAsStream("schema.sql")
            ?: throw InternalException("the resource schema.sql is missing")
    stream.use { String(it.readBytes(), Charsets.UTF_8) }
}

private data class SchemaObject(val type: String, val sql: String)

/**
 * The objects [SCHEMA_SQL] creates, as SQLite stores them and normalised, from running it on a database in memory
 * once.
 */
private val canonicalSchema: Result<Pair<Map<String, SchemaObject>, Map<String, String>>> by lazy {
    runCatching {
        DriverManager.getConnection("jdbc:sqlite::memory:").use { db ->
            db.createStatement().use { it.executeUpdate(SCHEMA_SQL) }
            val found = HashMap<String, SchemaObject>()
            val raw = HashMap<String, String>()
            db.createStatement().use { st ->
                st.executeQuery("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL").use { rs ->
                    while (rs.next()) {
                        found[rs.getString(2)] = SchemaObject(rs.getString(1), normalizeSql(rs.getString(3)))
                        raw[rs.getString(2)] = rs.getString(3)
                    }
                }
            }
            found to raw
        }
    }
}

private fun canonical(): Map<String, SchemaObject> = canonicalPair().first

private fun canonicalPair(): Pair<Map<String, SchemaObject>, Map<String, String>> =
    canonicalSchema.getOrElse { throw InternalException("the canonical schema does not build", it) }

/**
 * The indexes of the canonical schema that only make queries faster. A file written before they were added lacks
 * them; it is accepted (R12), [Maintenance.check] reports them and [Maintenance.repair] creates them.
 */
internal val OPTIMISATION_INDEXES: List<String> = listOf("nodes_parent", "nodes_head", "tombstones_version")

/** The optimisation indexes the file lacks, in the canonical schema's order (as every implementation lists them). */
internal fun Session.missingIndexes(): List<String> {
    val present =
        rows(listOf("name"), "FROM sqlite_schema WHERE type = 'index'") { bytesOf(it.value(0)) }
            .map { decodeUtf8Lossy(it) }
            .toSet()
    return OPTIMISATION_INDEXES.filter { it !in present }
}

/** Creates the optimisation index [name] as the canonical schema has it. */
internal fun Session.createIndex(name: String) {
    // the text as the schema has it, so that the file's schema is that of a new one
    val sql = canonicalPair().second[name]?.takeIf { name in OPTIMISATION_INDEXES }
        ?: throw InternalException("$name is no optimisation index")
    conn.exec(sql)
}

private data class StoredObject(val type: String, val name: String, val table: String, val sql: String?)

/** The tables SQLite adds on its own, for AUTOINCREMENT (allowed in extension tables) and ANALYZE, normalised. */
private val SQLITE_INTERNAL_TABLES =
    mapOf(
        "sqlite_sequence" to "CREATE TABLE sqlite_sequence(name,seq)",
        "sqlite_stat1" to "CREATE TABLE sqlite_stat1(tbl,idx,stat)",
        "sqlite_stat4" to "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)",
    )

/** SQLite's white space; U+00A0 is part of a name to SQLite. */
private fun isSqlSpace(c: Char): Boolean = c == ' ' || c == '\t' || c == '\n' || c == '\u000c' || c == '\r'

/**
 * Drops `--` comments and turns every run of white space into one space, so that comments, line endings and alignment
 * do not count when comparing a file's schema with the canonical one. (The schema has no `--` inside strings.)
 */
internal fun normalizeSql(s: String): String {
    val out = StringBuilder(s.length)
    var i = 0
    var space = false
    while (i < s.length) {
        if (s.startsWith("--", i)) {
            val nl = s.indexOf('\n', i)
            i = if (nl < 0) s.length else nl
            space = true
            continue
        }
        val c = s[i++]
        if (isSqlSpace(c)) {
            space = true
            continue
        }
        if (space && out.isNotEmpty()) out.append(' ')
        space = false
        out.append(c)
    }
    return out.toString()
}

/**
 * Rules R9 and R12: every object of the canonical schema is there and unchanged (comments and white space aside), but
 * for the [OPTIMISATION_INDEXES], which may be missing, and every other object is an extension table `x_…` or a
 * derived table `cache_…` (with the shadow tables of an FTS5 table such as `cache_search`, which share its prefix), or
 * an index on one.
 */
internal fun Session.checkSchema() {
    val canonical = canonical()
    val found = HashMap<String, SchemaObject>()
    val columns = listOf("type", "name", "tbl_name", "sql")
    val objects =
        rows(columns, "FROM sqlite_schema") { r ->
            try {
                StoredObject(r.text(0), r.text(1), r.text(2), r.textOrNull(3))
            } catch (_: FormatException) {
                throw fail(Code.NOT_A_CONTAINER, "the schema has text that is not UTF-8")
            }
        }
    for ((type, name, table, sql) in objects) {
        val known = canonical.containsKey(name)
        val knownTable = canonical.containsKey(table)
        val internal = SQLITE_INTERNAL_TABLES[name]
        when {
            known -> found[name] = SchemaObject(type, normalizeSql(sql ?: ""))
            // SQLite's own index for a UNIQUE or PRIMARY KEY constraint
            sql == null && type == "index" && knownTable -> {}
            // SQLite's own table for AUTOINCREMENT or ANALYZE
            sql != null && type == "table" && internal != null && internal == normalizeSql(sql) -> {}
            // an extension or derived table, or an index on one
            (type == "table" || type == "index") && isExtensionTable(table) -> {}
            else -> throw fail(Code.NOT_A_CONTAINER, "unknown $type in the schema")
        }
    }
    for ((name, want) in canonical) {
        // a file written before the optimisation indexes were added
        if (name in OPTIMISATION_INDEXES && name !in found) continue
        if (found[name] != want) throw fail(Code.NOT_A_CONTAINER, "schema object $name is missing or changed")
    }
}

/** Whether a table may be added to a container (rule R12): its name starts with `x_` (app data) or `cache_` (derived data). */
internal fun isExtensionTable(name: String): Boolean = name.startsWith("x_") || name.startsWith("cache_")
