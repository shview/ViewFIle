package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * gram 加速路径（候选集合 + 精确比较）与全扫路径必须在「命中集合」「命中顺序」上逐项一致；
 * 排序档位（完全相等 > 前缀 > 其他子串）要有明确契约；候选集合必须是命中的超集。
 *
 * 参照物是同一批行的两个快照：`buildFromRows(rows, gram = true)` 走加速，
 * `buildFromRows(rows, gram = false)` 走全扫——装配流水线完全相同，只差 gram。
 */
class SearchGramTest {
    // ---------- 夹具 ----------

    private class Fixture {
        val rows = ArrayList<SearchIndex.BuildRow>()
        val ids = HashMap<String, Long>()
        private var nextId = 1L

        fun dir(parent: Long, name: String): Long {
            val id = nextId++
            rows.add(SearchIndex.BuildRow(id, parent, name, true, 0, id))
            ids[name] = id
            return id
        }

        fun file(parent: Long, name: String, size: Long, mtime: Long): Long {
            val id = nextId++
            rows.add(SearchIndex.BuildRow(id, parent, name, false, size, mtime))
            ids[name] = id
            return id
        }

        fun id(name: String): Long = ids.getValue(name)

        fun index(withGram: Boolean): SearchIndex {
            val index = SearchIndex()
            index.publish(index.buildFromRows(rows, gram = withGram))
            return index
        }
    }

    private fun fixture(): Fixture {
        val f = Fixture()
        val storage = f.dir(0, "storage")
        val emulated = f.dir(storage, "emulated")
        val zero = f.dir(emulated, "0")
        val download = f.dir(zero, "Download")
        val dcim = f.dir(zero, "DCIM")
        f.file(download, "Log.txt", 32, 100)
        f.file(download, "MÜNCHEN.pdf", 2048, 200)
        f.file(download, "Report.PDF", 4096, 300)
        f.file(download, "中文 文件.txt", 8, 400)
        f.file(download, "photo.jpg", 8192, 500)
        f.file(download, ".hidden.log", 16, 600)
        f.file(download, "report", 64, 700)
        f.file(download, "report-2024.pdf", 128, 800)
        f.file(download, "my-report.txt", 256, 900)
        f.file(dcim, "IMG_0001.jpg", 16384, 1000)
        f.file(dcim, "document.pdf", 512, 1100)
        f.file(dcim, "docx-readme.txt", 256, 1200)
        val data = f.dir(0, "data")
        val dataDir = f.dir(data, "data")
        val app = f.dir(dataDir, "com.example")
        val files = f.dir(app, "files")
        f.file(files, "cache.bin", 64, 1300)
        f.file(files, "logs.txt", 128, 1400)
        return f
    }

    private data class Case(
        val query: String,
        val scopes: List<String>? = null,
        val category: String? = null,
        val hideDot: Boolean = false,
        val caseSensitive: Boolean = false,
    ) {
        override fun toString() =
            "query='$query' scopes=$scopes category=$category hideDot=$hideDot caseSensitive=$caseSensitive"
    }

    private data class Sig(val name: String, val path: String, val size: Long)

    private fun sigs(index: SearchIndex, result: SearchIndex.QueryResult): List<Sig> =
        index.hitsOf(result, 0, Int.MAX_VALUE).map { hit ->
            Sig(index.nameOf(hit), index.pathOf(hit), index.sizeOf(hit))
        }

    /**
     * 加速路径与全扫路径逐项比对。两边都走同一套「相关度分档」，所以顺序也必须一致——
     * 这正是排序档位不会破坏既有语义的证据。
     */
    private fun assertParity(label: String, accelerated: SearchIndex, fullScan: SearchIndex, cases: List<Case>) {
        for (case in cases) {
            val mine = accelerated.queryResult(case.query, Int.MAX_VALUE, case.scopes, case.category,
                case.hideDot, case.caseSensitive)
            val theirs = fullScan.queryResult(case.query, Int.MAX_VALUE, case.scopes, case.category,
                case.hideDot, case.caseSensitive)
            assertEquals("$label: 命中数 $case", theirs.totalBeforeLimit, mine.totalBeforeLimit)
            val mineSigs = sigs(accelerated, mine)
            val theirSigs = sigs(fullScan, theirs)
            assertEquals("$label: 命中顺序 $case", theirSigs.map { it.name }, mineSigs.map { it.name })
            assertEquals("$label: 命中内容 $case", theirSigs.sortedBy { it.path }, mineSigs.sortedBy { it.path })
            assertEquals("$label: pathsOf $case", fullScan.pathsOf(theirs), accelerated.pathsOf(mine))
            assertEquals("$label: 分页 $case",
                fullScan.hitsOf(theirs, 1, 4).map { fullScan.pathOf(it) },
                accelerated.hitsOf(mine, 1, 4).map { accelerated.pathOf(it) })
        }
    }

    private fun standardCases(): List<Case> = listOf(
        // 1 / 2 / 3 / 4 字节：短词走字节位图，长词走 trigram
        Case("a"),
        Case("do"),
        Case("doc"),
        Case("docx"),
        Case("log"),
        Case("pdf"),
        Case("txt"),
        Case(".txt"),
        Case(".txt", hideDot = true),
        Case("log txt"),
        Case("文件"),
        Case("中文"),
        // 大小写折叠：全扫与加速都必须一样
        Case("MÜNCHEN"),
        Case("münchen"),
        Case("MÜNCHEN", caseSensitive = true),
        Case("report"),
        Case("REPORT"),
        Case("REPORT", caseSensitive = true),
        // 范围 / 分类 / 范围过滤（这些只影响命中判定，不该影响候选）
        Case(">1kb"),
        Case("a", category = "image"),
        Case("jpg", category = "image"),
        Case("", scopes = listOf("/storage/emulated/0/Download")),
        Case("txt", scopes = listOf("/storage/emulated/0/Download")),
        Case("", scopes = listOf("/data/data")),
        Case("log", scopes = listOf("/storage/emulated/0/Download/DCIM")),
        // 通配元字符：现在只是普通字节，但要确认两条路径都不出事（策略层面见 policy 测试）
        Case("*"),
        Case("log*"),
        Case(""),
    )

    // ---------- 一致性 ----------

    @Test
    fun gramPathMatchesFullScanOnEveryQueryKind() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        val fullScan = f.index(withGram = false)
        assertNotNull(accelerated.publishedSnapshot().gram)
        assertNull(fullScan.publishedSnapshot().gram)
        assertParity("静态", accelerated, fullScan, standardCases())
    }

    @Test
    fun incrementalDeltasKeepTheGramPathInParity() {
        val f = fixture()
        val accelerated = f.index(withGram = true)

        // 一次同步提交：新增两个文件、删除一个文件、改名（删旧行 + 追加同 id）。
        val downloadId = f.id("Download")
        val delta = IndexDelta()
        delta.add(30, downloadId, "fresh-report.txt", isDir = false, size = 512, mtime = 1500)
        delta.add(31, downloadId, "GramProbe.log", isDir = false, size = 64, mtime = 1600)
        delta.removed.add(f.id("Log.txt"))
        delta.removed.add(f.id("my-report.txt"))
        delta.add(f.id("my-report.txt"), downloadId, "report-final.txt",
            isDir = false, size = 256, mtime = 900)

        // 参照库：同样内容的全量重建
        val rebuilt = ArrayList<SearchIndex.BuildRow>()
        for (row in f.rows) {
            when (row.id) {
                f.id("Log.txt") -> {} // 已删除
                f.id("my-report.txt") -> rebuilt.add(SearchIndex.BuildRow(row.id, row.parentId,
                    "report-final.txt", false, row.size, row.mtime))
                else -> rebuilt.add(row)
            }
        }
        rebuilt.add(SearchIndex.BuildRow(30, downloadId, "fresh-report.txt", false, 512, 1500))
        rebuilt.add(SearchIndex.BuildRow(31, downloadId, "GramProbe.log", false, 64, 1600))

        assertTrue("增量应当吃下", accelerated.applyDelta(delta))
        val rebuiltAccel = SearchIndex()
        rebuiltAccel.publish(rebuiltAccel.buildFromRows(rebuilt, gram = true))
        val rebuiltPlain = SearchIndex()
        rebuiltPlain.publish(rebuiltPlain.buildFromRows(rebuilt, gram = false))

        val cases = listOf(
            Case("log"), Case("gramprobe"), Case("report"), Case("fresh"), Case("report-final.txt"),
            Case("txt"), Case("o"), Case("", scopes = listOf("/storage/emulated/0/Download")),
        )
        // 加速（base gram + 尾部当候选）与「同内容全量重建（带 gram）」必须一致
        assertParity("增量对重建", accelerated, rebuiltAccel, cases)
        // 再和全扫参照比一遍，证明尾部行的候选处理也没漏
        assertParity("增量对全扫", accelerated, rebuiltPlain, cases)
    }

    @Test
    fun foldAfterThresholdKeepsResultsIdentical() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        accelerated.deltaLimits = DeltaLimits(maxTail = 1, maxTombstones = 1)

        // 尾部上限 = max(1, 行数/8)：加三行就吃不下 → 返回 false（生产路径会置脏并折叠）
        val delta = IndexDelta()
        val downloadId = f.id("Download")
        delta.add(30, downloadId, "a.log", isDir = false, size = 1, mtime = 1)
        delta.add(31, downloadId, "b.log", isDir = false, size = 1, mtime = 1)
        delta.add(32, downloadId, "c.log", isDir = false, size = 1, mtime = 1)
        assertFalse("阈值应触发折叠", accelerated.applyDelta(delta))

        // 折叠＝整份重建：加速与全扫两条路径对同一批行必须给出一样的结果
        val rebuiltAccel = SearchIndex()
        rebuiltAccel.publish(rebuiltAccel.buildFromRows(f.rows, gram = true))
        val rebuiltPlain = SearchIndex()
        rebuiltPlain.publish(rebuiltPlain.buildFromRows(f.rows, gram = false))
        assertParity("折叠后", rebuiltAccel, rebuiltPlain, standardCases())
    }

    // ---------- 排序档位 ----------

    @Test
    fun exactThenPrefixThenSubstringWithinNameOrder() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        val result = accelerated.queryResult("report", Int.MAX_VALUE)
        val names = accelerated.hitsOf(result, 0, Int.MAX_VALUE).map { accelerated.nameOf(it) }
        // 前缀档里 Report.PDF 折成 report.pdf 也算前缀；同档内按名字序（- 在 . 之前）
        assertEquals(listOf("report", "report-2024.pdf", "Report.PDF", "my-report.txt"), names)
        assertEquals(4, result.totalBeforeLimit)

        // 全扫参照给出同一顺序（档位与名字序都一致）
        val plain = f.index(withGram = false)
        val plainNames = plain.hitsOf(plain.queryResult("report", Int.MAX_VALUE), 0, Int.MAX_VALUE)
            .map { plain.nameOf(it) }
        assertEquals(names, plainNames)
    }

    @Test
    fun rankingRespectsLimitAndKeepsCountingTotal() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        val result = accelerated.queryResult("report", 2)
        val names = accelerated.hitsOf(result, 0, 2).map { accelerated.nameOf(it) }
        assertEquals(listOf("report", "report-2024.pdf"), names)
        assertEquals("命中总数不受 limit 影响", 4, result.totalBeforeLimit)
    }

    @Test
    fun nameSortIsExplicitAndAlphabetical() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        val result = accelerated.queryResult("report", Int.MAX_VALUE)
        accelerated.sortResult(result, "name", desc = false)
        val names = accelerated.hitsOf(result, 0, Int.MAX_VALUE).map { accelerated.nameOf(it).lowercase() }
        assertEquals(names.sorted(), names)
    }

    // ---------- 策略：哪些查询走加速、哪些回退 ----------

    @Test
    fun policyFallsBackOnlyWhenGramsCannotBeCandidates() {
        val f = fixture()
        val gram = f.index(withGram = true).publishedSnapshot().gram!!
        val tokens = { list: List<String> -> list.map { it.toByteArray(Charsets.UTF_8) } }

        assertNull("空查询（列目录）", gram.plan(tokens(emptyList())))
        assertNull("通配元字符", gram.plan(tokens(listOf("log*"))))
        assertNull("正则元字符", gram.plan(tokens(listOf("a[bc]"))))
        assertNull("问号", gram.plan(tokens(listOf("?"))))
        // 字面量子串（点号只是普通字节）仍然走加速
        assertNotNull("点号就是普通字节", gram.plan(tokens(listOf(".txt"))))

        // 索引里根本不存在的 trigram：返回空候选，比全扫更便宜且结果确定为空
        val none = gram.plan(tokens(listOf("zzzzq")))
        assertNotNull("不存在的 trigram 也是有效候选", none)
        assertTrue("不存在的 trigram 应当是空集合", none!!.isEmpty)
    }

    @Test
    fun candidateSetIsAlwaysASupersetOfRealHits() {
        val f = fixture()
        val accelerated = f.index(withGram = true)
        val plain = f.index(withGram = false)
        val gram = accelerated.publishedSnapshot().gram!!
        assertEquals("参照快照没有尾部行", 0, accelerated.publishedSnapshot().tailN)
        for (query in listOf("a", "do", "doc", "log", "report", "MÜNCHEN", "中文")) {
            val bits = gram.plan(listOf(query.toByteArray(Charsets.UTF_8)))
            assertNotNull("$query 应当走加速", bits)
            // 命中（来自全扫参照）必须落在候选集合里：两个快照的行序相同，行号可以直接比
            val hits = plain.hitsOf(plain.queryResult(query, Int.MAX_VALUE), 0, Int.MAX_VALUE)
            assertTrue("$query 应当有命中", hits.isNotEmpty())
            for (hit in hits) {
                assertTrue("$query 的命中 ${plain.nameOf(hit)} 不在候选集合里", bits!!.get(hit.idx))
            }
        }
    }

    @Test
    fun gramStatsLookReasonableForABiggerIndex() {
        val f = Fixture()
        val root = f.dir(0, "storage")
        val folder = f.dir(root, "Download")
        for (i in 0 until 20_000) {
            f.file(folder, if (i % 7 == 0) "report-$i.txt" else "file-$i.log", i.toLong(), i.toLong())
        }
        val index = f.index(withGram = true)
        val stats = index.publishedSnapshot().gram!!.stats()
        assertEquals(20_002, stats.rows)
        assertTrue("trigram 必须建起来", stats.trigrams > 1_000)
        assertTrue("倒排必须非空", stats.postings > 10_000)
        assertTrue("字节位图不能是 0", stats.byteBitmaps > 0)
        // 2 万行量级下估算应远小于 10 MB（44 万行按比例放大后再看是否在预算内）
        assertTrue("估算 ${stats.estimatedBytes} 字节", stats.estimatedBytes < 10_000_000L)
        // 加速路径在这个规模下也必须与全扫一致
        val plain = f.index(withGram = false)
        assertParity("2 万行", index, plain, listOf(
            Case("report"), Case("file-1"), Case("log"), Case("txt"), Case("9999"),
        ))
    }

    @Test
    fun foldTextAndFoldTokenAgreeWithNameFolding() {
        assertEquals("münchen.pdf",
            String(SearchGramText.foldText("MÜNCHEN.pdf"), Charsets.UTF_8))
        assertEquals("report.pdf",
            String(SearchGramText.foldToken("Report.PDF".toByteArray(Charsets.UTF_8)), Charsets.UTF_8))
        assertTrue(SearchGramText.hasWildcard("log*".toByteArray(Charsets.UTF_8)))
        assertTrue(SearchGramText.hasWildcard("a\\b".toByteArray(Charsets.UTF_8)))
        assertFalse(SearchGramText.hasWildcard("log.txt".toByteArray(Charsets.UTF_8)))
        assertFalse(SearchGramText.hasWildcard("中文".toByteArray(Charsets.UTF_8)))
    }
}
