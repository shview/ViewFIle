package com.viewfile.viewfile.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.ConcurrentHashMap

class IndexRevisionTest {
    @Test
    fun missingExplicitScopeDoesNotSearchTheWholeIndex() {
        val index = SearchIndex()
        val soa = SearchIndex.SoA(2).apply {
            namePool = "alphaalpha.txt".toByteArray()
            nameOff = intArrayOf(0, 5, 14)
            nameRef = intArrayOf(0, 1)
            sortIdx = intArrayOf(0, 1)
            parentId[0] = -1
            parentId[1] = 0
            isDir[0] = 1
            assignDirectoryIntervals(parentId, tin, tout)
        }
        index.publish(SearchIndex.Snapshot(soa, ConcurrentHashMap(), mapOf("/alpha" to 0, "/storage/emulated/0/alpha" to 0), emptyMap()))
        assertEquals(2, index.queryResult("alpha", 10).ids.size)
        assertEquals(0, index.queryResult("alpha", 10, listOf("/missing")).ids.size)
        assertEquals(0, index.queryResult("alpha", 10, emptyList()).ids.size)
        assertEquals(2, index.queryResult("alpha", 10, listOf("/")).ids.size)
        assertEquals(2, index.queryResult("alpha", 10, listOf("/missing", "/alpha")).ids.size)
        assertEquals(2, index.queryResult("alpha", 10, listOf("/sdcard/alpha/")).ids.size)
    }

    @Test
    fun denseOffsetsSupportSparse64BitIdsAndVeryDeepDirectories() {
        val ids = longArrayOf(1L, 3L, Int.MAX_VALUE.toLong() + 50L)
        assertEquals(0, findDenseEntry(ids, ids.size, 1))
        assertEquals(1, findDenseEntry(ids, ids.size, 3))
        assertEquals(2, findDenseEntry(ids, ids.size, Int.MAX_VALUE.toLong() + 50L))
        assertTrue(findDenseEntry(ids, ids.size, 2) < 0)

        val parent = IntArray(4000) { it - 1 }
        val tin = IntArray(parent.size)
        val tout = IntArray(parent.size)
        assignDirectoryIntervals(parent, tin, tout)
        assertArrayEquals(IntArray(parent.size) { it }, tin)
        assertArrayEquals(IntArray(parent.size) { parent.size }, tout)
    }

    @Test
    fun dirtyDirectoryNamesPreserveTrailingSpaces() {
        val name = "/storage/emulated/0/Download/space "
        assertTrue(name in planDirtyScope(setOf(name)).targets)
    }

    @Test
    fun completePrivilegedListingPreservesNamesAndDistinguishesAnEmptyDirectory() {
        val dir = "/data/data/dir"
        val nested = "/data/data/dir/\nchild "
        val missing = "/data/data/gone"
        val parser = listingParser(dir, nested, missing)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedRecord(nested, PROBE_B))
        parser.accept(privilegedRecord(missing, "gone|0|0"))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedRecord(nested, "directory|0|1000"))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedRecord(nested, PROBE_B))

        val result = parser.finish()
        assertEquals("\nchild ", result.listings[0].children.single().name)
        assertTrue(result.listings[1].children.isEmpty())
        assertEquals(listOf(missing), result.missing)
    }

    @Test
    fun promotedFullReconciliationRetainsExactScopes() {
        val coalescer = WatcherSyncCoalescer()
        val initial = checkNotNull(coalescer.submit(setOf("/first")))
        coalescer.submit(null)
        coalescer.submit(setOf("/later"))
        val recovery = checkNotNull(coalescer.complete(initial, false, true))
        assertEquals(null, recovery.dirtyDirectories)
        assertEquals(setOf("/first", "/later"), recovery.exactBeforeFull)
    }

    @Test(expected = IllegalStateException::class)
    fun incompletePrivilegedListingCannotApproveDeletion() {
        val dir = "/data/data/dir"
        val parser = listingParser(dir)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedSection(1))
        parser.finish()
    }
}
