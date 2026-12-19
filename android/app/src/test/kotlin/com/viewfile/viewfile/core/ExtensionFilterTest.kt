package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 自定义文件类别在引擎侧的表达：界面把「名称 + 扩展名集合」翻译成 [SearchIndex.queryResult]
 * 的 `extensions` 参数。这里钉住语义：大小写不敏感、只看名字后缀、与内置 category 叠加取交集、
 * 空集合等于不过滤。
 *
 * 注意：空查询 + 无 scope 会被「列目录」守卫挡住（返回 0 条），所以这里用带字面量的查询词
 * （"." 命中所有带后缀的名字）来观察过滤结果。
 */
class ExtensionFilterTest {
    private fun built(): SearchIndex {
        val rows = listOf(
            SearchIndex.BuildRow(1, 0, "root", true, 0, 1),
            SearchIndex.BuildRow(2, 1, "a.txt", false, 10, 1),
            SearchIndex.BuildRow(3, 1, "b.JPG", false, 10, 1),
            SearchIndex.BuildRow(4, 1, "c.tar.gz", false, 10, 1),
            SearchIndex.BuildRow(5, 1, "noext", false, 10, 1),
            SearchIndex.BuildRow(6, 1, "d.Png", false, 10, 1),
        )
        val index = SearchIndex()
        index.publish(index.buildFromRows(rows))
        return index
    }

    private fun names(
        index: SearchIndex,
        query: String,
        extensions: Set<String>? = null,
        category: String? = null,
    ): List<String> {
        val result = index.queryResult(query, Int.MAX_VALUE, null, category, false, false, extensions)
        return index.hitsOf(result, 0, Int.MAX_VALUE).map { index.nameOf(it) }.sorted()
    }

    @Test
    fun extensionFilterIsCaseInsensitiveAndMatchesTheSuffix() {
        val index = built()
        // "." 命中所有带后缀的名字；再按扩展名收窄，大小写不敏感。
        assertEquals(listOf("b.JPG", "d.Png"), names(index, ".", setOf("jpg", "png")))
        // 多段后缀只看最后一段。
        assertEquals(listOf("c.tar.gz"), names(index, ".", setOf("gz")))
    }

    @Test
    fun emptyExtensionSetMeansNoFiltering() {
        val index = built()
        // 同一个查询：带空集合与完全不传，结果必须一致（空集合在引擎里等同不过滤）。
        assertEquals(names(index, "a"), names(index, "a", emptySet()))
    }

    @Test
    fun unknownExtensionYieldsNothing() {
        val index = built()
        assertEquals(emptyList<String>(), names(index, ".", setOf("zzz")))
    }

    @Test
    fun extensionFilterIntersectsWithTheBuiltinCategory() {
        val index = built()
        // doc 类别包含 txt；再叠一个只允许 txt 的扩展名集合 → 只剩 a.txt。
        assertEquals(listOf("a.txt"), names(index, ".", setOf("txt"), category = "doc"))
        // doc 类别里没有 jpg，交集为空。
        assertEquals(emptyList<String>(), names(index, ".", setOf("jpg"), category = "doc"))
    }

    @Test
    fun filterStillWorksWithAQueryText() {
        val index = built()
        val result = index.queryResult("b", Int.MAX_VALUE, null, null, false, false, setOf("jpg"))
        assertEquals(
            listOf("b.JPG"),
            index.hitsOf(result, 0, Int.MAX_VALUE).map { index.nameOf(it) },
        )
    }
}
