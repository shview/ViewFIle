package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.zip.GZIPInputStream

class DesktopIndexWireTest {
    private data class Entry(
        val id: Long,
        val parent: Long,
        val name: String,
        val dir: Boolean = false,
        val size: Long = 0,
        val mtime: Long = 0,
    )

    @Test
    fun fullFrameUsesImplicitRootAndEscapesUtf8Names() {
        val rows = soa(
            Entry(2, 0, "Downloads", dir = true),
            Entry(9, 2, "引号 \"\\\n", size = 145, mtime = Long.MIN_VALUE),
        )
        val frame = DesktopIndexFrame("full", "abc", 4, entries = 2, rows = rows)
        assertEquals(listOf(
            "{\"version\":1,\"mode\":\"full\",\"epoch\":\"abc\",\"revision\":4,\"base\":0,\"entries\":2}",
            "[2,0,\"Downloads\",true,0,0]",
            "[9,2,\"引号 \\\"\\\\\\u000a\",false,145,-9223372036854775808]",
            "{\"done\":true}",
        ), lines(frame))
    }

    @Test
    fun fullFrameCarriesTheReadOnlyPhoneSettings() {
        val rows = soa(Entry(2, 0, "Downloads", dir = true))
        val frame = DesktopIndexFrame(
            "full", "abc", 4, entries = 1, rows = rows,
            settings = desktopSettingsOf(
                deep = true,
                system = false,
                pageSize = 8192L,
                root = true,
                storage = null,
                watchMode = "inotify",
                entries = 1,
            ),
        )
        val header = lines(frame).first()
        // 头部仍是合法 JSON，多了一个 settings 对象；拿不到的值写 null。
        assertEquals(
            "{\"version\":1,\"mode\":\"full\",\"epoch\":\"abc\",\"revision\":4,\"base\":0," +
                "\"entries\":1,\"settings\":{\"deep\":true,\"system\":false,\"compact\":true," +
                "\"root\":true,\"storage\":null,\"watch\":\"inotify\",\"entries\":1}}",
            header,
        )
    }
    @Test
    fun committedDeltaIsAlreadyVisibleBeforeTheMobileSnapshotRefreshes() {
        var revision = 0L
        val feed = DesktopIndexFeed({ ++revision })
        feed.publish("abc", soa(Entry(2, 0, "a", dir = true)), true, true, captureAvailable = true)
        feed.committed(listOf(DesktopRowChange(7, DesktopIndexRow(2, "b", false, 4, 1))), 1)
        feed.committed(listOf(
            DesktopRowChange(7, DesktopIndexRow(2, "B2", false, 5, 2)),
            DesktopRowChange(9, null),
        ), 0)

        val frame = feed.frame("abc", 1)
        assertEquals(listOf(
            "{\"version\":1,\"mode\":\"delta\",\"epoch\":\"abc\",\"revision\":3,\"base\":1,\"entries\":2}",
            "[7,2,\"B2\",false,5,2]",
            "[9]",
            "{\"done\":true}",
        ), lines(frame))
        val oldFull = feed.frame(null, null)
        assertEquals(1L, oldFull.revision)
        assertEquals(1, oldFull.entries)
        assertEquals(true, feed.shouldRefreshBaseline(oldFull))
        feed.publish("abc", soa(Entry(2, 0, "a", dir = true), Entry(7, 2, "B2")),
            true, true, captureAvailable = true)
        assertEquals("same", feed.frame("abc", 3).mode)
        assertEquals(3L, feed.frame(null, null).revision)
    }

    @Test
    fun overflowAndEvictionDoNotRollTheClientBackToTheOldFullFrame() {
        var revision = 0L
        val feed = DesktopIndexFeed({ ++revision }, maxRevisions = 2, maxChanges = 2)
        feed.publish("old", soa(Entry(1, 0, "a")), true, true, captureAvailable = true)
        val change = DesktopRowChange(1, DesktopIndexRow(0, "b", false, 0, 0))
        repeat(3) { feed.committed(listOf(change), 0) }
        assertEquals("waiting", feed.frame("old", 1).mode)
        assertEquals(true, feed.shouldRefreshBaseline(feed.frame("old", 1)))
        assertEquals("delta", feed.frame("old", 3).mode)
        feed.invalidate()
        assertEquals("waiting", feed.frame("old", 4).mode)
        feed.publish("old", soa(Entry(1, 0, "b")), true, true, captureAvailable = true)
        assertEquals("full", feed.frame("old", 4).mode)
        assertEquals(5L, feed.frame("old", 4).revision)
        feed.publish("new", soa(Entry(1, 0, "b")), true, true, captureAvailable = true)
        assertEquals("new", feed.frame("old", 5).epoch)
        assertEquals("full", feed.frame("old", 5).mode)
    }

    private fun soa(vararg entries: Entry): SearchIndex.SoA {
        val rows = SearchIndex.SoA(entries.size)
        rows.nameRef = IntArray(entries.size) { it }
        var end = 0
        for ((i, entry) in entries.withIndex()) {
            rows.entryId[i] = entry.id
            rows.parentId[i] = entries.indexOfFirst { it.id == entry.parent }
            rows.isDir[i] = if (entry.dir) 1 else 0
            rows.size[i] = entry.size
            rows.mtime[i] = entry.mtime
            rows.nameOff[i] = end
            val name = entry.name.toByteArray()
            name.copyInto(rows.namePool, end)
            end += name.size
        }
        rows.nameOff[entries.size] = end
        return rows
    }

    private fun lines(frame: DesktopIndexFrame): List<String> {
        val bytes = ByteArrayOutputStream()
        DesktopIndexWire.write(bytes, frame)
        return GZIPInputStream(ByteArrayInputStream(bytes.toByteArray()))
            .bufferedReader(Charsets.UTF_8).use { it.readLines() }
    }
}
