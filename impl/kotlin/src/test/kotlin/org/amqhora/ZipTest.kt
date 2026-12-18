package org.amqhora

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class ZipTest {
    private fun ByteArrayOutputStream.u16(x: Int) =
        write(ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(x.toShort()).array())

    private fun ByteArrayOutputStream.u32(x: Long) =
        write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(x.toInt()).array())

    /** A ZIP file of [count] empty stored entries named by number, and [between] the directory and the end record. */
    private fun manyEntries(count: Int, between: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        val directory = ByteArrayOutputStream()
        for (i in 0 until count) {
            val name = i.toString().toByteArray()
            val offset = out.size().toLong()
            out.u32(0x04034b50)
            out.write(byteArrayOf(20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0))
            out.write(ByteArray(12))
            out.u16(name.size)
            out.u16(0)
            out.write(name)
            directory.u32(0x02014b50)
            directory.write(byteArrayOf(20, 3, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0))
            directory.write(ByteArray(12))
            directory.u16(name.size)
            directory.write(ByteArray(8))
            directory.u32(0x81a4L shl 16)
            directory.u32(offset)
            directory.write(name)
        }
        val start = out.size().toLong()
        directory.writeTo(out)
        out.write(between)
        out.u32(0x06054b50)
        out.u32(0)
        out.u16(count)
        out.u16(count)
        out.u32(directory.size().toLong())
        out.u32(start)
        out.u16(0)
        return out.toByteArray()
    }

    // An end record that counts 65,535 entries holds that many when no ZIP64 records come before it; with them, the
    // file is refused.
    @Test
    fun sixtyFiveThousandFiveHundredThirtyFiveEntries() {
        val path = tempPath("a.zip")
        Files.write(path, manyEntries(ZIP_MAX_ENTRIES, ByteArray(0)))
        ZipReader.open(path).use { r ->
            assertEquals(ZIP_MAX_ENTRIES, r.entries.size)
            r.check()
        }
        val zip64 = ByteArrayOutputStream()
        zip64.u32(0x06064b50)
        zip64.write(ByteArray(52))
        zip64.u32(0x07064b50)
        zip64.write(ByteArray(16))
        Files.write(path, manyEntries(ZIP_MAX_ENTRIES, zip64.toByteArray()))
        assertFailsWith<DamagedArchiveException> { ZipReader.open(path).close() }
    }
}
