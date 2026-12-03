package com.viewfile.viewfile.core

import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RootScanCompatibilityTest {
    @Test
    fun privilegedScanBatchesNulDelimitedPathsAndChecksThePipeline() {
        val command = rootScanCommand(Area("/data/media/0/Android", "/storage/emulated/0/Android", 2))
        assertTrue(command.startsWith("set -o pipefail || exit 1; "))
        assertTrue(command.contains("/system/bin/find '/data/media/0/Android' -maxdepth 2"))
        assertTrue(command.contains("-print0 | /system/bin/xargs -0 -r -n 256"))
        assertTrue(command.contains("B%s\\n") && command.contains("%s\\0"))
        assertTrue(command.contains("exec /system/bin/stat"))
        assertFalse(command.contains("2>/dev/null"))
    }

    @Test
    fun textStatParserPreservesPathDelimitersAndConvertsTimestamps() {
        val path = "/data/media/0/Android/中文/pipe|quote's space"
        val file = requireNotNull(RootScanner.parseStatLine("$path|regular file|12|34"))
        assertEquals(path, file.rawPath)
        assertFalse(file.isDir)
        assertEquals(12L, file.size)
        assertEquals(34_000L, file.mtimeMs)

        val directory = requireNotNull(RootScanner.parseStatLine("$path|directory|0|35"))
        assertTrue(directory.isDir)
        assertEquals(35_000L, directory.mtimeMs)
    }

    @Test
    fun binaryParserSurvivesChunksAndArbitraryUtf8PathCharacters() {
        val paths = listOf(
            "/data/data/a\npipe|quote's space",
            "/data/data/中文/文件",
        )
        val payload = buildList<Byte> {
            addAll("B2\n".encodeToByteArray().toList())
            paths.forEach { addAll(it.encodeToByteArray().toList()); add(0.toByte()) }
            addAll("regular file|12|34\ndirectory|0|35\n".encodeToByteArray().toList())
        }.toByteArray()
        val records = ArrayList<RootBinaryRecord>()
        val parser = RootBinaryRecordParser(records::add)
        var offset = 0
        val chunks = intArrayOf(1, 2, 7, 3, 11, 5)
        var chunk = 0
        while (offset < payload.size) {
            val n = minOf(chunks[chunk++ % chunks.size], payload.size - offset)
            parser.accept(payload.copyOfRange(offset, offset + n))
            offset += n
        }
        parser.finish()
        assertEquals(paths, records.map { it.rawPath })
        assertEquals(listOf(12L, 0L), records.map { it.size })
    }

    @Test
    fun pathMappingRemapsOnlyTheExactRootAndItsDescendants() {
        val raw = RootScanner.RAW_MEDIA
        val display = RootScanner.FUSE_SDCARD
        assertEquals(display, RootScanner.toDisplay(raw))
        assertEquals("$display/Android/x", RootScanner.toDisplay("$raw/Android/x"))
        assertEquals("$raw/Android/x", RootScanner.toRaw("$display/Android/x"))
        assertEquals("${raw}1/Android/x", RootScanner.toDisplay("${raw}1/Android/x"))
        assertEquals("/data/data/x", RootScanner.toDisplay("/data/data/x"))
    }

    @Test
    fun malformedBinaryProtocolFailsClosed() {
        val malformed = listOf(
            "B0\n".encodeToByteArray(),
            "B257\n".encodeToByteArray(),
            byteArrayOf('B'.code.toByte(), '1'.code.toByte(), '\n'.code.toByte(),
                0xC3.toByte(), 0x28.toByte(), 0.toByte()),
            "B1\n/data/data/x\u0000regular|not-a-size|1\n".encodeToByteArray(),
            "B1\n/data/data/x\u0000regular|1\n".encodeToByteArray(),
            "B1\n/data/data/x\u0000regular|1|9223372036854776\n".encodeToByteArray(),
        )
        for (payload in malformed) {
            val failed = runCatching {
                RootBinaryRecordParser {}.apply { accept(payload); finish() }
            }.isFailure
            assertTrue(failed)
        }
        assertTrue(runCatching {
            RootBinaryRecordParser {}.apply {
                accept("B1\n/data/data/x\u0000".encodeToByteArray())
                finish()
            }
        }.isFailure)
    }

    @Test
    fun textStatParserRejectsIncompleteInvalidAndUnsupportedRecords() {
        assertNull(RootScanner.parseStatLine("/data/data/x|regular file|12"))
        assertNull(RootScanner.parseStatLine("/data/data/x|regular file|bad|34"))
        assertNull(RootScanner.parseStatLine("/data/data/x|regular file|12|bad"))
        assertNull(RootScanner.parseStatLine("/data/data/x|symbolic link|12|34"))
    }

    @Test
    fun buildArtifactCleanupDeletesAllSidecarsAndIsIdempotent() {
        val dir = Files.createTempDirectory("vf-build-cleanup").toFile()
        val build = dir.resolve("index-new.db")
        val main = dir.resolve("index.db").apply { writeText("old-main") }
        buildArtifacts(build).forEach { it.writeText("temporary") }

        assertEquals(4, deleteBuildArtifacts(build).deleted)
        assertEquals(0, deleteBuildArtifacts(build).deleted)
        assertEquals("old-main", main.readText())
        assertTrue(buildArtifacts(build).none { it.exists() })
        dir.deleteRecursively()
    }
}
