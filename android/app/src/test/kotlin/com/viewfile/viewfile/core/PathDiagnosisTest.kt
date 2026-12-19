package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 「这个路径为什么没被索引」的判定顺序：不存在 → 读不到 → 被范围规则排除 → 超过深度 →
 * 在索引 / 父目录在索引 / 都不在。这里只钉顺序与结论，不碰文件系统和数据库。
 */
class PathDiagnosisTest {
    private fun diagnose(
        path: String = "/storage/emulated/0/Download/a.pdf",
        exists: Boolean = true,
        readable: Boolean = true,
        isDir: Boolean = false,
        inIndex: Boolean = false,
        parentInIndex: Boolean = true,
        allowedByScope: Boolean = true,
        scopeReason: String? = null,
        withinDepth: Boolean = true,
    ) = diagnosePathCore(
        path, exists, readable, isDir, inIndex, parentInIndex, allowedByScope, scopeReason, withinDepth,
    )

    @Test
    fun aMissingPathIsReportedBeforeAnythingElse() {
        val result = diagnose("/x/y", exists = false, readable = false, allowedByScope = false)
        assertEquals("missing", result["verdict"])
        assertTrue(result["hint"].toString().contains("不存在"))
    }

    @Test
    fun unreadablePathsPointAtThePrivilegeTier() {
        val result = diagnose("/data/data/com.example/files/a.pdf", readable = false,
            parentInIndex = false)
        assertEquals("no_permission", result["verdict"])
        assertTrue(result["hint"].toString().contains("root"))
    }

    @Test
    fun scopeExclusionKeepsTheReason() {
        val result = diagnose(allowedByScope = false, scopeReason = "扩展名已在排除列表：tmp")
        assertEquals("excluded", result["verdict"])
        assertEquals("扩展名已在排除列表：tmp", result["hint"])
    }

    @Test
    fun depthLimitIsItsOwnVerdict() {
        val result = diagnose("/data/data/com.example/db/x.db", withinDepth = false)
        assertEquals("too_deep", result["verdict"])
        assertTrue(result["hint"].toString().contains("深度索引"))
    }

    @Test
    fun indexedDirectoryIsReportedAsIndexed() {
        val result = diagnose("/storage/emulated/0/Download", isDir = true, inIndex = true)
        assertEquals("indexed", result["verdict"])
        assertEquals(true, result["inIndex"])
        assertEquals(true, result["withinScope"])
    }

    @Test
    fun aFileUnderAnIndexedDirectoryIsExplainedByItsParent() {
        val result = diagnose(parentInIndex = true)
        assertEquals("parent_indexed", result["verdict"])
        assertTrue(result["hint"].toString().contains("父目录"))
    }

    @Test
    fun aFileWithNoIndexedParentIsTheLastResortVerdict() {
        val result = diagnose("/storage/emulated/0/Unknown/a.pdf", parentInIndex = false)
        assertEquals("parent_not_indexed", result["verdict"])
        assertTrue(result["hint"].toString().contains("索引范围"))
    }
}
