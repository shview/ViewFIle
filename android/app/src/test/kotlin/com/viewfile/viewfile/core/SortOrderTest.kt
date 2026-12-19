package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 搜索排序约定：`relevance` 表示不重排（queryResult 自己给的「完全相等 > 前缀 > 子串」），
 * `name` 升序是严格字母序（按折叠名比较）。这两个顺序对同一批数据必须不同，否则切换没有意义。
 */
class SortOrderTest {
    private fun sample(): SearchIndex {
        val rows = listOf(
            SearchIndex.BuildRow(1, 0, "storage", true, 0, 1),
            SearchIndex.BuildRow(2, 1, "emulated", true, 0, 2),
            SearchIndex.BuildRow(3, 2, "0", true, 0, 2),
            SearchIndex.BuildRow(4, 3, "Download", true, 0, 2),
            SearchIndex.BuildRow(5, 4, "report", false, 10, 3),
            SearchIndex.BuildRow(6, 4, "aaa-report.txt", false, 10, 4),
            SearchIndex.BuildRow(7, 4, "my-report-draft.log", false, 10, 5),
            SearchIndex.BuildRow(8, 4, "Report.PDF", false, 10, 6),
        )
        val index = SearchIndex()
        index.publish(index.buildFromRows(rows))
        return index
    }

    private fun names(index: SearchIndex, result: SearchIndex.QueryResult): List<String> =
        index.hitsOf(result, 0, Int.MAX_VALUE).map { index.nameOf(it) }

    @Test
    fun relevanceKeepsExactThenPrefixThenSubstring() {
        val index = sample()
        val result = index.queryResult("report", Int.MAX_VALUE, null)
        assertEquals(
            listOf("report", "Report.PDF", "aaa-report.txt", "my-report-draft.log"),
            names(index, result),
        )
    }

    @Test
    fun nameAscendingIsStrictFoldedAlphabet() {
        val index = sample()
        val result = index.queryResult("report", Int.MAX_VALUE, null)
        index.sortResult(result, "name", false)
        assertEquals(
            listOf("aaa-report.txt", "my-report-draft.log", "report", "Report.PDF"),
            names(index, result),
        )
    }

    @Test
    fun descendingNameSortIsTheReverse() {
        val index = sample()
        val result = index.queryResult("report", Int.MAX_VALUE, null)
        index.sortResult(result, "name", true)
        assertEquals(
            listOf("Report.PDF", "report", "my-report-draft.log", "aaa-report.txt"),
            names(index, result),
        )
    }

    @Test
    fun onlyRelevanceSkipsResorting() {
        // relevance 不重排；其余键（含不认识的值）一律走 sortResult。
        assertFalse(shouldSortByQueryKey(SORT_RELEVANCE))
        assertTrue(shouldSortByQueryKey("name"))
        assertTrue(shouldSortByQueryKey("size"))
        assertTrue(shouldSortByQueryKey("time"))
    }

    @Test
    fun emptyQueryKeepsAlphabeticalOrderSoDirectoryListingIsUnaffected() {
        // 列目录（空查询 + scope）没有相关度可言：所有命中同属一档，档内就是折叠名序。
        // 注意 scope 区间本身也包含那个目录行（既有语义），所以列表里带上 Download。
        val index = sample()
        val result = index.queryResult("", Int.MAX_VALUE, listOf("/storage/emulated/0/Download"))
        assertEquals(
            listOf("aaa-report.txt", "Download", "my-report-draft.log", "report", "Report.PDF"),
            names(index, result),
        )
    }
}
