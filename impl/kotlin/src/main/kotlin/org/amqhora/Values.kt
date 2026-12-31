package org.amqhora

import java.nio.ByteBuffer

// Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in extension tables"): the app stores what
// [Encryption.sealValue] returns, and a rekey finds it there and seals it again. The checks, and their order, follow
// `spec/Amqhora/Values.lean`.

/** The type of a column of a primary key: SQLite's code in the row bytes of a sealed value's context. */
internal enum class KeyKind(val code: Byte) {
    INTEGER(1),
    TEXT(3),
    BLOB(4),
    ;

    companion object {
        /** The kind of a column declared as [type]; `null` for a type a key cannot have. */
        fun of(type: String): KeyKind? = when (type) {
            "INTEGER", "INT" -> INTEGER
            "TEXT" -> TEXT
            "BLOB" -> BLOB
            else -> null
        }
    }
}

/** A table of an app that can hold sealed values: `STRICT`, with a primary key of integers, text and BLOBs. */
internal class ValueTable(
    val name: String,
    /** The primary key, in its order. */
    val key: List<Pair<String, KeyKind>>,
    /** The columns that can hold a sealed value, in the table's order. */
    val columns: List<String>,
) {
    /** The columns of the key, as [Session.rows] takes them. */
    val keyColumns = key.map { quoted(it.first) }

    /** The rows whose [column] holds a value sealed under the header `?`, in the key's order. */
    fun findSql(column: String): String {
        val c = quoted(column)
        return "FROM ${quoted(name)} WHERE typeof($c) = 'blob' AND length($c) >= $SEAL_OVERHEAD " +
            "AND substr($c, 1, $HEADER_SIZE) = ? ORDER BY ${keyColumns.joinToString(", ") { "$it COLLATE BINARY" }}"
    }

    val rowSql = "WHERE " + keyColumns.joinToString(" AND ") { "$it = ? COLLATE BINARY" }

    fun updateSql(column: String): String = "UPDATE ${quoted(name)} SET ${quoted(column)} = ? $rowSql"
}

/** Where a rekey found a sealed value that opens; not what it holds, since an app's table can be large. */
internal class StoredValue(val table: ValueTable, val column: String, val row: List<SqlValue>)

/** [name] as an identifier in SQL. */
internal fun quoted(name: String): String = "\"" + name.replace("\"", "\"\"") + "\""

/** The kind of a value in a key; `null` for one a key cannot have. */
private fun kindOf(value: SqlValue): KeyKind? = when (value) {
    is SqlValue.Integer -> KeyKind.INTEGER
    is SqlValue.Text -> KeyKind.TEXT
    is SqlValue.Blob -> KeyKind.BLOB
    else -> null
}

/** The row of an app's call; [InvalidArgumentException] for a value a key cannot have. */
internal fun keyParts(row: List<Any>): List<SqlValue> = row.map { part ->
    when (part) {
        is Long -> SqlValue.Integer(part)
        is Int -> SqlValue.Integer(part.toLong())
        is String -> SqlValue.Text(utf8OrNull(part) ?: throw InvalidArgumentException("the row's key is not Unicode"))
        is ByteArray -> SqlValue.Blob(part)
        else -> throw InvalidArgumentException("a row's key is made of Long, Int, String and ByteArray")
    }
}

/**
 * Binds a sealed value to its table, column and row. Each part of the key comes with its type and length, so that no
 * two keys look the same.
 */
internal fun valueContext(table: String, column: String, row: List<SqlValue>): ByteArray {
    val parts = row.map { part ->
        val bytes = when (part) {
            is SqlValue.Integer -> ByteBuffer.allocate(8).putLong(part.value).array()
            is SqlValue.Text -> part.bytes
            is SqlValue.Blob -> part.bytes
            else -> null
        }
        val kind = kindOf(part)
        if (bytes == null || kind == null) throw fail(Code.CORRUPT, "a row with a sealed value has a damaged key")
        ByteBuffer.allocate(9 + bytes.size).put(kind.code).putLong(bytes.size.toLong()).put(bytes).array()
    }
    return sealContext("$table.$column", *parts.toTypedArray())
}

/** `INVALID_TABLE` for a name that is no extension table's. */
internal fun checkValueTable(table: String) {
    ensure(isValidExtensionName(table), Code.INVALID_TABLE) { "'$table' is not x_… or cache_… with a-z, 0-9 and _" }
}

/** Whether a rekey would find a value sealed for this place; else [InvalidArgumentException]. */
internal fun Session.checkValuePlace(table: String, column: String, row: List<SqlValue>) {
    val found =
        valueTable(table)
            ?: throw InvalidArgumentException("$table is not a STRICT table with a key of INTEGER, TEXT or BLOB")
    if (column !in found.columns) {
        throw InvalidArgumentException("$table has no column '$column' of type BLOB or ANY outside its key")
    }
    if (found.key.map { it.second } != row.map { kindOf(it) }) {
        throw InvalidArgumentException("the row does not match the primary key of $table")
    }
    // a collation or function only the app's connection has would make the rekey fail: better now
    conn.prepareStatement(typedQuery(found.keyColumns, found.findSql(column))).close()
    conn.prepareStatement(found.updateSql(column)).close()
}

/** The table [name] if it can hold sealed values. */
private fun Session.valueTable(name: String): ValueTable? {
    val strict =
        "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table' AND strict)"
    if (!flag(strict, name)) return null
    val key = ArrayList<Triple<Long, String, KeyKind>>()
    val columns = ArrayList<String>()
    each(listOf("name", "upper(type)", "pk", "hidden"), "FROM pragma_table_xinfo(?) ORDER BY cid", name) { r ->
        val position = r.long(2)
        if (position > 0) {
            key.add(Triple(position, r.text(0), KeyKind.of(r.text(1)) ?: return null))
        } else if (r.long(3) == 0L && r.text(1) in listOf("BLOB", "ANY")) {
            columns.add(r.text(0))
        }
    }
    if (key.isEmpty()) return null
    return ValueTable(name, key.sortedBy { it.first }.map { it.second to it.third }, columns)
}

/**
 * Every value sealed with [from] in the apps' tables: by table name, then the column's place, then the key. One that
 * does not open is `CORRUPT`.
 */
internal fun Session.checkValues(from: DataKey): List<StoredValue> {
    val header = byteArrayOf(SEALED_VERSION) + from.id
    // a virtual table has no root page
    val names = rows(
        listOf("name"),
        "FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 " +
            "AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name",
    ) { it.text(0) }
    val found = ArrayList<StoredValue>()
    for (table in names.filter(::isValidExtensionName).mapNotNull { valueTable(it) }) {
        for (column in table.columns) {
            val values = rows(table.keyColumns, table.findSql(column), header) { r ->
                StoredValue(table, column, table.key.indices.map(r::value))
            }
            for (v in values) {
                checkInterrupted()
                openStored(v, from).fill(0) // CORRUPT
            }
            found.addAll(values)
        }
    }
    return found
}

private fun Session.openStored(v: StoredValue, from: DataKey): ByteArray {
    val place = valueContext(v.table.name, v.column, v.row)
    val sealed =
        row(listOf(quoted(v.column)), "FROM ${quoted(v.table.name)} ${v.table.rowSql}", *v.row.toTypedArray()) {
            it.blob(0)
        } ?: throw InternalException("a sealed value went")
    return openWith(from.seal, from.id, place, sealed)
        ?: throw fail(
            Code.CORRUPT,
            "a sealed value in ${v.table.name}.${v.column} does not open: it is damaged, or its row or name changed",
        )
}

/** Seals with [to] what [checkValues] found, sealed with [from] now, in that order. */
internal fun Session.resealValues(values: List<StoredValue>, from: DataKey, to: DataKey) {
    for (v in values) {
        val plain = openStored(v, from)
        val sealed = sealFor(to, valueContext(v.table.name, v.column, v.row), plain)
        plain.fill(0)
        val changed = execute(v.table.updateSql(v.column), sealed, *v.row.toTypedArray())
        if (changed != 1) throw InternalException("$changed rows of ${v.table.name} have one key")
    }
}
