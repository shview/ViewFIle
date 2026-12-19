package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 置脏年龄的契约：桌面端连着时旧快照被钉住，折叠会被推迟，但推迟必须有上限
 * （见 `Engine.foldBlockedByPin`）。这里只钉住时间语义本身。
 */
class SearchIndexStaleTest {
    private fun rows(): List<SearchIndex.BuildRow> = listOf(
        SearchIndex.BuildRow(1, 0, "root", true, 0, 1),
        SearchIndex.BuildRow(2, 1, "a.txt", false, 1, 1),
    )

    @Test
    fun freshIndexHasNoStaleAge() {
        val index = SearchIndex()
        assertTrue(index.isStale())
        // 从未置脏过：没有参考时刻，年龄按 0 算，调用方不会因此提前折叠。
        assertEquals(0L, index.staleForMs())
    }

    @Test
    fun publishingClearsTheStaleAge() {
        val index = SearchIndex()
        index.publish(index.buildFromRows(rows()))
        assertTrue(!index.isStale())
        assertEquals(0L, index.staleForMs())

        index.markStale()
        assertTrue(index.isStale())
        Thread.sleep(30)
        assertTrue("stale age should grow, was ${index.staleForMs()}", index.staleForMs() >= 20L)

        index.publish(index.buildFromRows(rows()))
        assertTrue(!index.isStale())
        assertEquals(0L, index.staleForMs())
    }

    @Test
    fun markingAgainDoesNotResetTheAge() {
        val index = SearchIndex()
        index.publish(index.buildFromRows(rows()))
        index.markStale()
        Thread.sleep(30)
        val first = index.staleForMs()
        index.markStale()
        val second = index.staleForMs()
        assertTrue("marking again must not restart the clock ($first -> $second)", second >= first)
    }
}
