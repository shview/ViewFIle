package com.viewfile.viewfile.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SearchFoldTest {
    @Test
    fun `only names with non-ASCII letters need a folded copy`() {
        assertTrue(needsUnicodeFold("MÜNCHEN.pdf"))
        assertTrue(needsUnicodeFold("ΣΊΣΥΦΟΣ"))
        assertFalse(needsUnicodeFold("Report.PDF"))
        // 中文没有大小写，不能为它多占一份名字
        assertFalse(needsUnicodeFold("中文文件.txt"))
        assertFalse(needsUnicodeFold(""))
    }

    @Test
    fun `a lowercased query matches the folded bytes of a name`() {
        val name = "MÜNCHEN.pdf"
        val folded = name.lowercase().toByteArray(Charsets.UTF_8)
        val query = "münchen".toByteArray(Charsets.UTF_8)
        assertTrue(bytesContain(folded, 0, folded.size, query, fold = false))

        // 只做 ASCII 折叠时对不上，这正是修复之前的行为。
        val raw = name.toByteArray(Charsets.UTF_8)
        assertFalse(bytesContain(raw, 0, raw.size, query, fold = true))
        // ASCII 的大写照样靠折叠命中。
        assertTrue(bytesContain(raw, 0, raw.size, ".PDF".lowercase().toByteArray(), fold = true))
        // 敏感比较不折叠。
        assertFalse(bytesContain(raw, 0, raw.size, "münchen.pdf".toByteArray(), fold = false))
    }
}
