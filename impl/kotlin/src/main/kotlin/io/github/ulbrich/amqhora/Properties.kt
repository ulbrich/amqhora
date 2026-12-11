package io.github.ulbrich.amqhora

/**
 * The app's own container metadata (README 2.8), reached through [Container.properties]: keys and values of text.
 * It holds no state of its own.
 */
public class Properties internal constructor(private val container: Container) {
    /** The value of one app property; `null` if it is not set. */
    public fun get(key: String): String? {
        if (!isValidUnicode(key)) return null
        return container.locked { s ->
            s.row(listOf("value"), "FROM container_properties WHERE key = ?", key) {
                it.text(0)
            }
        }
    }

    /** Every app property, sorted by key (byte order of the UTF-8 encoding). */
    public fun all(): Map<String, String> = container.view { s ->
        val pairs =
            s.rows(listOf("key", "value"), "FROM container_properties ORDER BY key") {
                it.text(0) to it.text(1)
            }
        LinkedHashMap<String, String>().apply { putAll(pairs) }
    }

    /**
     * Sets an app property. Keys have 1 to 255 bytes, values at most 64 KiB, both valid Unicode; otherwise it fails
     * with `INVALID_PROPERTY`.
     */
    public fun set(key: String, value: String) {
        val k = utf8OrNull(key)
        if (k == null || k.isEmpty() || k.size > MAX_PROPERTY_KEY_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "invalid property key (${k?.size} bytes)")
        }
        val v = utf8OrNull(value)
        if (v == null || v.size > MAX_PROPERTY_VALUE_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "invalid property value (${v?.size} bytes)")
        }
        container.change {
            s,
            _,
            ->
            s.execute("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", key, value)
        }
    }

    /** Removes an app property; nothing happens if it is not set. */
    public fun remove(key: String) {
        if (!isValidUnicode(key)) return
        container.change { s, _ -> s.execute("DELETE FROM container_properties WHERE key = ?", key) }
    }
}
