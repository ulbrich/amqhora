package io.github.ulbrich.amqhora

/** Writes compact JSON (RFC 8259): objects, arrays, strings, integers, booleans and `null`. */
internal class JsonWriter {
    private val out = StringBuilder()
    private var first = true

    private fun separate() {
        if (!first) out.append(',')
        first = false
    }

    fun obj(body: JsonWriter.() -> Unit) {
        separate()
        out.append('{')
        first = true
        body()
        out.append('}')
        first = false
    }

    fun <T> array(items: Iterable<T>, each: JsonWriter.(T) -> Unit) {
        separate()
        out.append('[')
        first = true
        for (item in items) each(item)
        out.append(']')
        first = false
    }

    private fun key(name: String) {
        separate()
        string(name)
        out.append(':')
        first = true
    }

    fun field(name: String, body: JsonWriter.() -> Unit) {
        key(name)
        body()
    }

    fun field(name: String, value: String?) {
        key(name)
        value(value)
    }

    fun field(name: String, value: Long?) {
        key(name)
        value(value)
    }

    fun field(name: String, value: Boolean) {
        key(name)
        separate()
        out.append(value)
    }

    fun value(s: String?) {
        separate()
        if (s == null) out.append("null") else string(s)
    }

    fun value(n: Long?) {
        separate()
        out.append(n?.toString() ?: "null")
    }

    private fun string(s: String) {
        out.append('"')
        for (c in s) {
            when {
                c == '"' -> out.append("\\\"")
                c == '\\' -> out.append("\\\\")
                c == '\n' -> out.append("\\n")
                c == '\r' -> out.append("\\r")
                c == '\t' -> out.append("\\t")
                c < ' ' || c == '\u007f' -> out.append(String.format("\\u%04x", c.code))
                else -> out.append(c)
            }
        }
        out.append('"')
    }

    override fun toString(): String = out.toString()
}
