package org.amqhora

import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.ByteArrayInputStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * The runner of conformance/write_guard.json: each statement in the callback of a write, which either runs and
 * commits with the new version or is refused, and then changes nothing, also when the callback ignores the error
 * (conformance/README.md, "write_guard.json").
 */
class WriteGuardConformanceTest {
    @Test
    fun writeGuardJson() {
        val doc = conformanceJson("write_guard.json")
        assertEquals("amqhora-conformance/1", doc.str("format"))
        val problems = mutableListOf<String>()
        val (c, _) = testContainer(tempPath("guard.amqhora"))
        c.use {
            c.openAppConnection().use { app ->
                app.createStatement().use { st ->
                    for (s in doc.jsonObject.getValue("setup").jsonArray) st.execute(s.jsonPrimitive.content)
                }
                val f = c.createFile(Id.ROOT, "a")
                c.setKeepCopies(f, null)
                c.search.query("a")

                fun attempt(sql: String, values: List<String>, ignore: Boolean): Throwable? = try {
                    c.write(
                        f,
                        ByteArrayInputStream("x".toByteArray()),
                        VersionOptions(mediaType = "text/plain") { tx ->
                            try {
                                tx.execute(sql, *values.toTypedArray())
                            } catch (e: Exception) {
                                if (!ignore) throw e
                            }
                        },
                    )
                    null
                } catch (e: Exception) {
                    e
                }
                for (case in doc.jsonObject.getValue("cases").jsonArray) {
                    val sql = case.str("sql")
                    val values = case.jsonObject.getValue("values").jsonArray.map { it.jsonPrimitive.content }
                    val what = "${case.str("name")}: ${JsonPrimitive(sql)}"
                    if (case.str("expect") == "ok") {
                        attempt(sql, values, false)?.let { problems += "$what: $it" }
                        continue
                    }
                    val before = c.maintenance.dump()
                    for (ignore in listOf(false, true)) {
                        val e = attempt(sql, values, ignore)
                        if (e !is InvalidArgumentException) problems += "$what (ignored: $ignore): $e"
                        if (c.maintenance.dump() != before) problems += "$what (ignored: $ignore) changed the container"
                    }
                }
                for (q in doc.jsonObject.getValue("final").jsonArray) {
                    val got =
                        app.createStatement().use { st ->
                            st.executeQuery(q.str("sql")).use { rs ->
                                rs.next()
                                rs.getString(1)
                            }
                        }
                    if (got != q.str("value")) problems += "${q.str("sql")}: $got, want ${q.str("value")}"
                }
            }
        }
        assertTrue(problems.isEmpty(), problems.joinToString("\n"))
    }
}
