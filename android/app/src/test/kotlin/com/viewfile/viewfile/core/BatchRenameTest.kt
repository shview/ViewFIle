package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BatchRenameTest {
    private fun item(path: String, name: String) = BatchRename.Item(path, name)

    private fun states(vararg existing: String): (Set<String>) -> Map<String, BatchRename.PathState> =
        { paths ->
            paths.associateWith {
                if (it in existing) BatchRename.PathState.EXISTS else BatchRename.PathState.MISSING
            }
        }

    @Test
    fun previewRejectsExistingAndDuplicateTargets() {
        val rows = BatchRename.prepare(
            listOf(item("/docs/a", "copy"), item("/docs/b", "copy"), item("/docs/c", "d"),
                item("/docs/g", "h")),
            states("/docs/a", "/docs/b", "/docs/c", "/docs/d", "/docs/g"),
        )
        assertEquals(listOf("批次内出现重复目标名称", "批次内出现重复目标名称", "已存在同名项目", null),
            rows.map { it.error })
        val result = BatchRename.apply(rows) { _, _ -> error("a conflict blocks the entire batch") }
        assertEquals(0, result["succeeded"])
    }

    @Test
    fun previewRejectsNestedPathsAndMoveIntoAnotherSelectedSource() {
        val rows = BatchRename.prepare(
            listOf(item("/docs/a", "new-a"), item("/docs/a/item", "item"),
                item("/docs/one", "two"), item("/docs/two", "one")),
            states(),
        )
        assertEquals(listOf("父目录和子项目不能同时重命名", "父目录和子项目不能同时重命名",
            "目标路径是批次中的其他源项目", "目标路径是批次中的其他源项目"), rows.map { it.error })
    }

    @Test
    fun applyReturnsActualChangesOnlyAfterSuccessfulFilesystemCall() {
        val rows = BatchRename.prepare(
            listOf(item("/docs/a", "new-a"), item("/docs/b", "new-b"), item("/docs/c", "c")),
            states("/docs/a", "/docs/b", "/docs/c"),
        )
        val result = BatchRename.apply(rows) { path, name ->
            when (path) {
                "/docs/a" -> {
                    assertEquals("new-a", name)
                    null
                }
                "/docs/b" -> "已存在同名项目"
                else -> error("unchanged files must not be renamed")
            }
        }
        assertEquals(1, result["succeeded"])
        assertEquals(false, result["ok"])
        val details = result["rows"] as List<*>
        val first = details[0] as Map<*, *>
        assertEquals("/docs/new-a", first["target"])
        assertEquals(true, first["applied"])
        val second = details[1] as Map<*, *>
        assertEquals("已存在同名项目", second["error"])
        assertEquals(false, second["applied"])
        val unchanged = details[2] as Map<*, *>
        assertEquals(false, unchanged["changed"])
        assertEquals(false, unchanged["applied"])
        assertFalse(BatchRename.validName(".."))
        assertFalse(BatchRename.validName("中".repeat(86)))
        assertTrue(BatchRename.validName(" 开头和结尾 "))
    }
}
