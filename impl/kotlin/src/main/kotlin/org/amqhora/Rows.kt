package org.amqhora

import java.sql.Connection
import java.sql.PreparedStatement
import java.sql.ResultSet
import java.sql.Types

/**
 * A value of any SQLite type, byte for byte: text that is not UTF-8 stays as it is (I6: names are bytes; a leading
 * U+FEFF stays).
 */
internal sealed class SqlValue {
    object Null : SqlValue()

    class Integer(val value: Long) : SqlValue()

    class Real(val value: Double) : SqlValue()

    class Text(val bytes: ByteArray) : SqlValue()

    class Blob(val bytes: ByteArray) : SqlValue()

    companion object {
        /** Text as it is stored; the caller checked that [s] is valid Unicode. */
        fun text(s: String): Text = Text(utf8OrNull(s) ?: throw InternalException("text that is not valid Unicode"))
    }
}

/** One row of a query, every column with its own type. */
internal class Row(private val values: Array<SqlValue>) {
    fun value(i: Int): SqlValue = values[i]

    fun isNull(i: Int): Boolean = values[i] === SqlValue.Null

    private fun damaged(i: Int, want: String): FormatException =
        fail(Code.CORRUPT, "a stored value is damaged: column $i is not $want")

    /** An integer; anything else is `CORRUPT`. */
    fun long(i: Int): Long = (values[i] as? SqlValue.Integer)?.value ?: throw damaged(i, "an integer")

    fun longOrNull(i: Int): Long? = if (isNull(i)) null else long(i)

    /** A boolean stored as the integer 0 or 1, as the schema's CHECK constraints have flags; anything else is `CORRUPT`. */
    fun bool(i: Int): Boolean = when (long(i)) {
        0L -> false
        1L -> true
        else -> throw damaged(i, "0 or 1")
    }

    /** Text, exactly; `CORRUPT` for another type or text that is not UTF-8. */
    fun text(i: Int): String = storedText((values[i] as? SqlValue.Text)?.bytes ?: throw damaged(i, "text"))

    fun textOrNull(i: Int): String? = if (isNull(i)) null else text(i)

    /** The bytes of a BLOB; anything else is `CORRUPT`. */
    fun blob(i: Int): ByteArray = (values[i] as? SqlValue.Blob)?.bytes ?: throw damaged(i, "a BLOB")

    fun blobOrNull(i: Int): ByteArray? = if (isNull(i)) null else blob(i)

    /** An ID: a BLOB of 16 bytes. */
    fun id(i: Int): Id = Id.fromBytesOrNull(blob(i)) ?: throw damaged(i, "an ID")

    fun idOrNull(i: Int): Id? = if (isNull(i)) null else id(i)

    /** A content hash: a BLOB of 32 bytes. */
    fun hash(i: Int): ContentHash {
        val b = blob(i)
        if (b.size != 32) throw damaged(i, "a hash")
        return ContentHash(b)
    }
}

/** The SQL that selects every expression of [columns] with its type, `typeof(e), e` for each, then [rest]. */
internal fun typedQuery(columns: List<String>, rest: String): String =
    "SELECT ${columns.joinToString(", ") { "typeof($it), $it" }} $rest"

/** Runs a [typedQuery] of [columns] columns and passes each row to [f]. */
internal inline fun PreparedStatement.eachRow(columns: Int, f: (Row) -> Unit) {
    executeQuery().use { rs ->
        while (rs.next()) f(rs.typedRow(columns))
    }
}

/**
 * [sql] with every `?` whose parameter is [SqlValue.Text] written as `CAST(? AS TEXT)`, so that [bindAll] can bind
 * the exact bytes of stored text, which need not be UTF-8 (decision G1), and the value keeps its type. Only plain `?`
 * placeholders are counted; quoted parts of the SQL are skipped.
 */
internal fun withTextCasts(sql: String, params: Array<out Any?>): String {
    if (params.none { it is SqlValue.Text }) return sql
    val out = StringBuilder(sql.length + 16)
    var n = 0
    var quote: Char? = null
    for ((i, c) in sql.withIndex()) {
        when {
            quote != null -> if (c == quote) quote = null
            c == '\'' || c == '"' -> quote = c
            c == '?' -> {
                if (i + 1 < sql.length && sql[i + 1].isDigit()) {
                    throw InternalException("text bytes need plain ? placeholders")
                }
                if (n < params.size && params[n] is SqlValue.Text) {
                    out.append("CAST(? AS TEXT)")
                    n++
                    continue
                }
                n++
            }
        }
        out.append(c)
    }
    return out.toString()
}

/**
 * Binds the parameters of a statement: IDs, hashes and byte arrays as BLOBs, strings as text, numbers, booleans, and
 * [SqlValue]s with their own type. The SQL must come from [withTextCasts]: stored text is bound as its bytes and cast.
 */
internal fun PreparedStatement.bindAll(params: Array<out Any?>) {
    for ((n, p) in params.withIndex()) {
        val i = n + 1
        when (p) {
            null -> setNull(i, Types.NULL)
            is Id -> setBytes(i, p.toBytes())
            is ContentHash -> setBytes(i, p.bytes)
            is ByteArray -> setBytes(i, p)
            is String -> {
                // sqlite-jdbc would write an unpaired surrogate as "?": callers check text first
                if (!isValidUnicode(p)) throw InternalException("text that is not valid Unicode")
                setString(i, p)
            }
            is Long -> setLong(i, p)
            is Int -> setLong(i, p.toLong())
            is Boolean -> setLong(i, if (p) 1 else 0)
            is SqlValue ->
                when (p) {
                    SqlValue.Null -> setNull(i, Types.NULL)
                    is SqlValue.Integer -> setLong(i, p.value)
                    is SqlValue.Real -> setDouble(i, p.value)
                    // the exact bytes, made text again by the CAST that withTextCasts wrote
                    is SqlValue.Text -> setBytes(i, p.bytes)
                    is SqlValue.Blob -> setBytes(i, p.bytes)
                }
            else -> throw InternalException("cannot bind a ${p.javaClass.name}")
        }
    }
}

/** Reads the current row of a [typedQuery] of [n] columns. */
internal fun ResultSet.typedRow(n: Int): Row = Row(
    Array(n) { c ->
        val type = getString(2 * c + 1)
        val i = 2 * c + 2
        when (type) {
            "integer" -> SqlValue.Integer(getLong(i))
            "real" -> SqlValue.Real(getDouble(i))
            "text" -> SqlValue.Text(getBytes(i) ?: ByteArray(0))
            "blob" -> SqlValue.Blob(getBytes(i) ?: ByteArray(0))
            else -> SqlValue.Null
        }
    },
)

/** Runs a statement that returns no rows. */
internal fun Connection.exec(sql: String) {
    createStatement().use { it.executeUpdate(sql) }
}
