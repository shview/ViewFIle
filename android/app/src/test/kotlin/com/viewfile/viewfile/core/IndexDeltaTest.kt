package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.zip.GZIPInputStream

/**
 * 增量（尾部追加 + 墓碑 + 覆盖）与「同内容整份重建」必须逐项一致：
 * 条目数、查询命中与顺序、`pathsOf`、目录统计、目录列表、桌面 full 帧、代次递增。
 *
 * 参照物用 `SearchIndex.buildFromRows`，走的是和 `prepare` 同一段装配代码，
 * 所以比较的是同一条流水线，而不是测试自己另写一套。
 */
class IndexDeltaTest {
    // ---------- 假数据库：与 SyncScanner 对数据库的写操作一一对应 ----------

    private class FakeRow(
        val id: Long,
        val parent: Long,
        val name: String,
        val dir: Boolean,
        val size: Long,
        val mtime: Long,
    )

    private class FakeDb {
        private val byId = LinkedHashMap<Long, FakeRow>()
        private var nextId = 100L

        fun row(id: Long): FakeRow? = byId[id]

        fun add(parent: Long, name: String, dir: Boolean, size: Long, mtime: Long, id: Long = -1): FakeRow {
            val use = if (id > 0) id else nextId++
            if (id > 0) nextId = maxOf(nextId, id + 1)
            val row = FakeRow(use, parent, name, dir, if (dir) 0 else size, mtime)
            byId[use] = row
            return row
        }

        fun update(id: Long, size: Long, mtime: Long) {
            val old = byId[id] ?: return
            byId[id] = FakeRow(old.id, old.parent, old.name, old.dir, if (old.dir) 0 else size, mtime)
        }

        fun removeOnly(id: Long) {
            byId.remove(id)
        }

        fun removeSubtree(id: Long): List<Long> {
            val ids = subtreeIds(id)
            for (gone in ids) byId.remove(gone)
            return ids
        }

        fun subtreeIds(id: Long): List<Long> {
            val out = ArrayList<Long>()
            val queue = ArrayDeque<Long>()
            queue.add(id)
            while (queue.isNotEmpty()) {
                val current = queue.removeFirst()
                if (!byId.containsKey(current)) continue
                out.add(current)
                for (row in byId.values) if (row.parent == current) queue.add(row.id)
            }
            return out
        }

        fun childId(parent: Long, name: String): Long =
            byId.values.first { it.parent == parent && it.name == name }.id

        fun path(id: Long): String {
            val parts = ArrayList<String>()
            var current = id
            while (true) {
                val row = byId[current] ?: break
                parts.add(row.name)
                if (row.parent == 0L) break
                current = row.parent
            }
            parts.reverse()
            return "/" + parts.joinToString("/")
        }

        fun buildRows(): List<SearchIndex.BuildRow> =
            byId.values.sortedBy { it.id }.map {
                SearchIndex.BuildRow(it.id, it.parent, it.name, it.dir, it.size, it.mtime)
            }
    }

    /** 同时改假数据库和增量，并复刻 SyncScanner 在索引侧的维护动作（markDir / pruneDirMaps）。 */
    private class Harness {
        val db = FakeDb()
        val index = SearchIndex()
        val roots = HashMap<String, Long>()

        fun start(): Harness {
            fun chain(names: List<String>): Long {
                var current = 0L
                for (name in names) current = db.add(current, name, dir = true, size = 0, mtime = 0).id
                return current
            }
            val storage = chain(listOf("storage", "emulated", "0"))
            val data = chain(listOf("data", "data"))
            roots["storage"] = storage
            roots["data"] = data
            roots["download"] = db.add(storage, "Download", dir = true, size = 0, mtime = 10).id
            roots["dcim"] = db.add(storage, "DCIM", dir = true, size = 0, mtime = 20).id
            db.add(roots.getValue("download"), "Log.txt", dir = false, size = 32, mtime = 100)
            db.add(roots.getValue("download"), "MÜNCHEN.pdf", dir = false, size = 2048, mtime = 200)
            db.add(roots.getValue("download"), "Report.PDF", dir = false, size = 4096, mtime = 300)
            db.add(roots.getValue("download"), "中文 文件.txt", dir = false, size = 8, mtime = 400)
            db.add(roots.getValue("download"), "photo.jpg", dir = false, size = 8192, mtime = 500)
            db.add(roots.getValue("dcim"), "IMG_0001.jpg", dir = false, size = 16384, mtime = 600)
            val example = db.add(data, "com.example", dir = true, size = 0, mtime = 700).id
            db.add(example, "cache.bin", dir = false, size = 64, mtime = 710)
            index.publish(index.buildFromRows(db.buildRows()))
            return this
        }

        fun addFile(delta: IndexDelta, parent: Long, name: String, size: Long = 1, mtime: Long = 1, id: Long = -1): Long {
            val row = db.add(parent, name, dir = false, size = size, mtime = mtime, id = id)
            delta.add(row.id, parent, name, isDir = false, size = size, mtime = mtime)
            return row.id
        }

        fun addDir(delta: IndexDelta, parent: Long, name: String, mtime: Long = 0, id: Long = -1): Long {
            val row = db.add(parent, name, dir = true, size = 0, mtime = mtime, id = id)
            delta.add(row.id, parent, name, isDir = true, size = 0, mtime = mtime, path = db.path(row.id))
            return row.id
        }

        fun update(delta: IndexDelta, id: Long, size: Long, mtime: Long) {
            db.update(id, size, mtime)
            delta.update(id, size, mtime)
        }

        fun deleteFile(delta: IndexDelta, id: Long) {
            db.removeOnly(id)
            delta.removed.add(id)
        }

        /** 整棵子树删除：数据库删子行，索引记子树墓碑并按生产代码的做法摘掉目录映射。 */
        fun deleteTree(delta: IndexDelta, id: Long) {
            val path = db.path(id)
            db.removeSubtree(id)
            delta.removedSubtrees.add(id)
            index.pruneDirMaps(path)
        }

        /** 文件 → 目录：数据库先删旧行再插入同名的目录行。 */
        fun replaceWithDir(delta: IndexDelta, fileId: Long, parent: Long, name: String, mtime: Long = 0): Long {
            db.removeOnly(fileId)
            delta.removed.add(fileId)
            return addDir(delta, parent, name, mtime)
        }

        /** 目录 → 文件：先删整棵子树，再插入同名的文件行。 */
        fun replaceWithFile(delta: IndexDelta, dirId: Long, parent: Long, name: String, size: Long, mtime: Long): Long {
            deleteTree(delta, dirId)
            return addFile(delta, parent, name, size = size, mtime = mtime)
        }

        fun fold() {
            index.publish(index.buildFromRows(db.buildRows()))
        }
    }

    // ---------- 比较 ----------

    private data class Sig(
        val name: String,
        val path: String,
        val size: Long,
        val mtime: Long,
        val dir: Boolean,
    )

    private data class Case(
        val query: String,
        val scopes: List<String>?,
        val category: String? = null,
        val hideDot: Boolean = false,
        val caseSensitive: Boolean = false,
    ) {
        override fun toString() =
            "query='$query' scopes=$scopes category=$category hideDot=$hideDot caseSensitive=$caseSensitive"
    }

    private fun signatures(index: SearchIndex, result: SearchIndex.QueryResult): List<Sig> =
        index.hitsOf(result, 0, Int.MAX_VALUE).map { hit ->
            Sig(index.nameOf(hit), index.pathOf(hit), index.sizeOf(hit), index.mtimeOf(hit),
                index.isDirOf(hit))
        }

    private fun frameLines(index: SearchIndex): List<String> {
        val frame = DesktopIndexFrame("full", "epoch", 0, entries = index.size(),
            snap = index.publishedSnapshot())
        val bytes = ByteArrayOutputStream()
        DesktopIndexWire.write(bytes, frame)
        return GZIPInputStream(ByteArrayInputStream(bytes.toByteArray()))
            .bufferedReader(Charsets.UTF_8).use { it.readLines() }
    }

    /** 增量索引与「同内容整份重建」的逐项对比。 */
    private fun assertSame(label: String, harness: Harness) {
        val index = harness.index
        val ref = SearchIndex()
        ref.publish(ref.buildFromRows(harness.db.buildRows()))

        assertEquals("$label: 条目数", ref.size(), index.size())
        assertEquals("$label: 目录列表", ref.directoryPaths().sorted(), index.directoryPaths().sorted())
        for (path in ref.directoryPaths()) {
            assertEquals("$label: 统计 $path", ref.statsFor(path), index.statsFor(path))
        }

        val cases = listOf(
            Case("", listOf("/storage/emulated/0")),
            Case("", listOf("/storage/emulated/0/Download")),
            Case("", listOf("/storage/emulated/0/Download/新增目录")),
            Case("", null),
            Case("log", null),
            Case("txt", listOf("/storage/emulated/0/Download")),
            Case("MÜNCHEN", null),
            Case("münchen.txt", null),
            Case("münchen", null),
            Case("MÜNCHEN", null, caseSensitive = true),
            Case("a", null, "image"),
            Case(">1kb", null),
            Case("zip", null),
            // 尾部行上的隐藏项判定：两条结果必须一致（base 与尾部走不同的名字池）
            Case("", listOf("/storage/emulated/0/Download"), hideDot = true),
            Case("", listOf("/storage/emulated/0/Download")),
        )
        for (case in cases) {
            val mine = index.queryResult(case.query, Int.MAX_VALUE, case.scopes, case.category,
                case.hideDot, case.caseSensitive)
            val theirs = ref.queryResult(case.query, Int.MAX_VALUE, case.scopes, case.category,
                case.hideDot, case.caseSensitive)
            assertEquals("$label: 命中数 $case", theirs.totalBeforeLimit, mine.totalBeforeLimit)
            val mineSigs = signatures(index, mine)
            val theirSigs = signatures(ref, theirs)
            // 排序按折叠名：名字序列必须完全一致（同名条目之间的先后不作要求）
            assertEquals("$label: 命中顺序 $case",
                theirSigs.map { it.name.lowercase() }, mineSigs.map { it.name.lowercase() })
            assertEquals("$label: 命中内容 $case",
                theirSigs.sortedBy { it.path }, mineSigs.sortedBy { it.path })
            assertEquals("$label: pathsOf $case", ref.pathsOf(theirs), index.pathsOf(mine))
            assertEquals("$label: 分页 $case",
                ref.hitsOf(theirs, 2, 5).map { ref.pathOf(it) },
                index.hitsOf(mine, 2, 5).map { index.pathOf(it) })
        }

        // 桌面 full 帧：行按 id 映射比较（base 行在前、尾部行在后，行序不作要求）
        val mineFrame = frameLines(index)
        val theirFrame = frameLines(ref)
        assertEquals("$label: 帧头", theirFrame.first(), mineFrame.first())
        assertEquals("$label: 帧尾", theirFrame.last(), mineFrame.last())
        val mineRows = mineFrame.subList(1, mineFrame.size - 1).sorted()
        val theirRows = theirFrame.subList(1, theirFrame.size - 1).sorted()
        assertEquals("$label: 帧行数", theirRows.size, mineRows.size)
        assertEquals("$label: 帧内容", theirRows, mineRows)
        assertEquals("$label: 帧行数=活条目数", index.size(), mineRows.size)
    }

    // ---------- 增量 vs 全量 ----------

    @Test
    fun sequentialDeltasMatchAFullRebuild() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")
        val dcim = harness.roots.getValue("dcim")

        // 1) 新增文件
        val delta1 = IndexDelta()
        harness.addFile(delta1, download, "新文件.txt", size = 64, mtime = 900)
        harness.addFile(delta1, download, "NEW-PHOTO.JPG", size = 2048, mtime = 910)
        harness.addFile(delta1, download, "MÜNCHEN2.pdf", size = 1024, mtime = 915)
        harness.addFile(delta1, download, ".hidden-tail.log", size = 3, mtime = 916)
        assertTrue(harness.index.applyDelta(delta1))
        assertSame("新增文件", harness)

        // 2) 新增目录（含深层链）
        val delta2 = IndexDelta()
        val added = harness.addDir(delta2, download, "新增目录")
        harness.addFile(delta2, added, "inner.txt", size = 12, mtime = 920)
        val nested = harness.addDir(delta2, added, "nested")
        val deep = harness.addDir(delta2, nested, "deep")
        harness.addFile(delta2, deep, "deep.log", size = 4, mtime = 930)
        assertTrue(harness.index.applyDelta(delta2))
        assertSame("新增目录链", harness)

        // 3) 大小/时间原地改（文件与目录都覆盖）
        val delta3 = IndexDelta()
        harness.update(delta3, harness.db.childId(download, "Log.txt"), size = 128, mtime = 940)
        harness.update(delta3, download, size = 0, mtime = 950)
        assertTrue(harness.index.applyDelta(delta3))
        assertSame("原地改", harness)

        // 4) 删除单个文件
        val delta4 = IndexDelta()
        harness.deleteFile(delta4, harness.db.childId(download, "NEW-PHOTO.JPG"))
        assertTrue(harness.index.applyDelta(delta4))
        assertSame("删除文件", harness)

        // 5) 删除整棵子树
        val delta5 = IndexDelta()
        harness.deleteTree(delta5, added)
        assertTrue(harness.index.applyDelta(delta5))
        assertSame("删除子树", harness)

        // 6) 类型变化：文件 → 目录、目录 → 文件
        val delta6 = IndexDelta()
        harness.replaceWithDir(delta6, harness.db.childId(download, "中文 文件.txt"), download, "中文 文件.txt")
        val cacheDir = harness.db.childId(harness.roots.getValue("data"), "com.example")
        harness.replaceWithFile(delta6, cacheDir, harness.roots.getValue("data"), "com.example", size = 2048,
            mtime = 960)
        assertTrue(harness.index.applyDelta(delta6))
        assertSame("类型变化", harness)

        // 7) 改名（数据库里就是删除 + 插入）
        val delta7 = IndexDelta()
        harness.deleteFile(delta7, harness.db.childId(download, "Log.txt"))
        harness.addFile(delta7, download, "Log-2026.txt", size = 128, mtime = 970)
        assertTrue(harness.index.applyDelta(delta7))
        assertSame("改名", harness)

        // 8) 批量追加与批量删除，尾部继续增长
        val delta8 = IndexDelta()
        repeat(20) { i -> harness.addFile(delta8, download, "batch-$i.zip", size = (i + 1) * 1024L, mtime = 1000L + i) }
        assertTrue(harness.index.applyDelta(delta8))
        assertSame("批量追加", harness)

        val delta9 = IndexDelta()
        repeat(5) { i -> harness.deleteFile(delta9, harness.db.childId(download, "batch-$i.zip")) }
        assertTrue(harness.index.applyDelta(delta9))
        assertSame("批量删除", harness)

        // 9) 目录删除后仍然能被后续增量引用（父行定位走尾部/base 两条路径）
        val delta10 = IndexDelta()
        val fresh = harness.addDir(delta10, dcim, "fresh")
        harness.addFile(delta10, fresh, "leaf.log", size = 7, mtime = 1010)
        assertTrue(harness.index.applyDelta(delta10))
        assertSame("新目录后续写入", harness)
    }

    @Test
    fun recycledRowIdBecomesANewTailRow() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")

        val doomed = harness.addFile(IndexDelta(), download, "tmp.bin", size = 7, mtime = 900)
        val recycle = IndexDelta()
        harness.deleteFile(recycle, doomed)
        // SQLite 的 rowid 会复用刚被删掉的这一行 id
        harness.addFile(recycle, download, "reused.bin", size = 9, mtime = 910, id = doomed)
        assertTrue(harness.index.applyDelta(recycle))
        assertSame("id 复用", harness)

        val follow = IndexDelta()
        harness.update(follow, doomed, size = 11, mtime = 920)
        assertTrue(harness.index.applyDelta(follow))
        assertSame("id 复用的后续更新", harness)

        val remove = IndexDelta()
        harness.deleteFile(remove, doomed)
        assertTrue(harness.index.applyDelta(remove))
        assertSame("id 复用的后续删除", harness)
    }

    @Test
    fun deepIncrementalChainsStayAddressable() {
        val harness = Harness().start()
        var deepest = harness.roots.getValue("download")

        val delta = IndexDelta()
        repeat(120) { i ->
            deepest = harness.addDir(delta, deepest, "level-$i")
            harness.addFile(delta, deepest, "leaf-$i.txt", size = i.toLong(), mtime = 1000L + i)
        }
        assertTrue(harness.index.applyDelta(delta))
        assertSame("深链", harness)

        val expected = "/storage/emulated/0/Download" + (0 until 120).joinToString("") { "/level-$it" }
        assertEquals(expected, harness.db.path(deepest))
        // 深层目录作为范围查询仍然可用（尾部本地区间）；范围包含目录自身，和 base 行的语义一致
        val result = harness.index.queryResult("", Int.MAX_VALUE, listOf(expected))
        assertEquals(2, result.totalBeforeLimit)
    }

    @Test
    fun existingQueryResultKeepsReadingItsOwnSnapshot() {
        val harness = Harness().start()
        val index = harness.index
        val download = harness.roots.getValue("download")

        val before = index.queryResult("", Int.MAX_VALUE, listOf("/storage/emulated/0/Download"))
        val beforeSigs = signatures(index, before)
        val beforePaths = index.pathsOf(before)
        assertTrue(beforeSigs.size >= 4)

        val delta = IndexDelta()
        repeat(30) { i -> harness.addFile(delta, download, "after-$i.log", size = 1, mtime = 1) }
        harness.addDir(delta, download, "之后新增的目录")
        harness.deleteFile(delta, harness.db.childId(download, "Log.txt"))
        // 原地改大小/时间也不能让旧结果跟着变
        harness.update(delta, harness.db.childId(download, "MÜNCHEN.pdf"), size = 4096, mtime = 99999)
        assertTrue(index.applyDelta(delta))

        // 旧结果仍然从它自己的快照读：不越界、不串名、不丢原有命中
        assertEquals(beforeSigs, signatures(index, before))
        assertEquals(beforePaths, index.pathsOf(before))
        // 新查询能看到新增的行
        val after = index.queryResult("", Int.MAX_VALUE, listOf("/storage/emulated/0/Download"))
        assertTrue(after.totalBeforeLimit > before.totalBeforeLimit)
        assertSame("隔离", harness)
    }

    @Test
    fun deletingABaseSubtreeAlsoKillsTailRowsUnderIt() {
        val harness = Harness().start()
        val dcim = harness.roots.getValue("dcim")

        // 先往 base 目录下追加尾部行（新文件 + 新子目录 + 深层文件）
        val grow = IndexDelta()
        val tailDir = harness.addDir(grow, dcim, "taildir")
        harness.addFile(grow, dcim, "tailfile.txt", size = 5, mtime = 5)
        val inner = harness.addDir(grow, tailDir, "inner")
        harness.addFile(grow, inner, "b.txt", size = 3, mtime = 3)
        assertTrue(harness.index.applyDelta(grow))
        assertSame("追加尾部行", harness)

        // 再整棵删掉 base 目录：挂在它下面的尾部行必须跟着消失
        val drop = IndexDelta()
        harness.deleteTree(drop, dcim)
        assertTrue(harness.index.applyDelta(drop))
        assertSame("base 子树删除带走尾部行", harness)

        // 删掉之后，原本只在尾部存在的那些名字再也查不到
        assertEquals(0, harness.index.queryResult("tailfile", Int.MAX_VALUE).totalBeforeLimit)
        assertEquals(0, harness.index.queryResult("b.txt", Int.MAX_VALUE).totalBeforeLimit)
    }

    @Test
    fun deletingATailSubtreeRemovesItsInterval() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")

        val grow = IndexDelta()
        val tailDir = harness.addDir(grow, download, "tail-sub")
        harness.addFile(grow, tailDir, "a.txt", size = 1, mtime = 1)
        val inner = harness.addDir(grow, tailDir, "inner")
        harness.addFile(grow, inner, "b.txt", size = 2, mtime = 2)
        harness.addFile(grow, download, "sibling.txt", size = 4, mtime = 4)
        assertTrue(harness.index.applyDelta(grow))
        assertSame("尾部子树建立", harness)

        val drop = IndexDelta()
        harness.deleteTree(drop, tailDir)
        assertTrue(harness.index.applyDelta(drop))
        assertSame("尾部子树删除", harness)

        // 兄弟行不受影响，被删子树里的行一条都不剩
        val remaining = harness.index.queryResult("", Int.MAX_VALUE, listOf("/storage/emulated/0/Download"))
        val paths = harness.index.pathsOf(remaining)
        assertTrue(paths.any { it.endsWith("/sibling.txt") })
        assertTrue(paths.none { it.endsWith("/a.txt") || it.endsWith("/b.txt") })
    }

    @Test
    fun manySmallDeltasStayConsistent() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")

        // 连续 120 次单行追加：尾部容量增长与有序 run 归并都不能掉语义
        repeat(120) { i ->
            val delta = IndexDelta()
            harness.addFile(delta, download, "small-$i.txt", size = (i % 7 + 1).toLong(), mtime = i.toLong())
            assertTrue("第 $i 次增量", harness.index.applyDelta(delta))
        }
        assertSame("多次小增量", harness)

        // 连续覆盖：覆盖记录按代累积、旧值必须还能用来算统计增量
        val ids = listOf("small-0.txt", "small-1.txt", "small-2.txt")
            .map { harness.db.childId(download, it) }
        repeat(50) { i ->
            val delta = IndexDelta()
            harness.update(delta, ids[i % ids.size], size = 100L + i, mtime = 5000L + i)
            assertTrue("第 $i 次覆盖", harness.index.applyDelta(delta))
        }
        assertSame("多次覆盖", harness)
    }

    // ---------- 折叠 ----------

    @Test
    fun tailLimitTriggersFoldWithoutChangingSemantics() {
        val harness = Harness().start()
        harness.index.deltaLimits = DeltaLimits(maxTail = 4, maxTombstones = 1_000, maxOverrideRatio = 1.0)
        val download = harness.roots.getValue("download")

        val first = IndexDelta()
        repeat(4) { i -> harness.addFile(first, download, "tail-$i.txt", size = 1, mtime = 1) }
        assertTrue(harness.index.applyDelta(first))
        assertSame("尾部未到上限", harness)

        val overflow = IndexDelta()
        harness.addFile(overflow, download, "overflow.txt", size = 1, mtime = 1)
        assertFalse(harness.index.applyDelta(overflow))
        harness.index.markStale()
        harness.fold()
        assertFalse(harness.index.isStale())
        assertSame("折叠后", harness)
    }

    @Test
    fun tombstoneLimitTriggersFoldWithoutChangingSemantics() {
        val harness = Harness().start()
        harness.index.deltaLimits = DeltaLimits(maxTail = 1_000, maxTombstones = 2, maxOverrideRatio = 1.0)
        val download = harness.roots.getValue("download")

        val removals = IndexDelta()
        harness.deleteFile(removals, harness.db.childId(download, "Log.txt"))
        harness.deleteFile(removals, harness.db.childId(download, "photo.jpg"))
        harness.deleteFile(removals, harness.db.childId(download, "Report.PDF"))
        assertFalse(harness.index.applyDelta(removals))
        harness.index.markStale()
        harness.fold()
        assertSame("墓碑折叠", harness)
    }

    @Test
    fun subtitleTreeRemovalTriggersFoldWhenItExceedsTheBudget() {
        val harness = Harness().start()
        harness.index.deltaLimits = DeltaLimits(maxTail = 1_000, maxTombstones = 1, maxOverrideRatio = 1.0)
        val removed = IndexDelta()
        harness.deleteTree(removed, harness.roots.getValue("dcim"))
        assertFalse(harness.index.applyDelta(removed))
        harness.index.markStale()
        harness.fold()
        assertSame("子树墓碑折叠", harness)
    }

    @Test
    fun overrideLimitTriggersFoldWithoutChangingSemantics() {
        val harness = Harness().start()
        harness.index.deltaLimits = DeltaLimits(maxTail = 1_000, maxTombstones = 1_000, maxOverrideRatio = 0.0)
        val download = harness.roots.getValue("download")

        val updates = IndexDelta()
        harness.update(updates, harness.db.childId(download, "Log.txt"), size = 64, mtime = 900)
        assertFalse(harness.index.applyDelta(updates))
        harness.index.markStale()
        harness.fold()
        assertSame("覆盖折叠", harness)
    }

    @Test
    fun ageLimitTriggersFoldWithoutChangingSemantics() {
        val harness = Harness().start()
        harness.index.deltaLimits = DeltaLimits(maxTail = 1_000, maxTombstones = 1_000,
            maxOverrideRatio = 1.0, maxAgeMs = 1)
        val download = harness.roots.getValue("download")

        val first = IndexDelta()
        harness.addFile(first, download, "age-1.txt", size = 1, mtime = 1)
        assertTrue(harness.index.applyDelta(first))
        Thread.sleep(3)
        val second = IndexDelta()
        harness.addFile(second, download, "age-2.txt", size = 1, mtime = 1)
        assertFalse(harness.index.applyDelta(second))
        harness.index.markStale()
        harness.fold()
        assertSame("代数年龄折叠", harness)
    }

    @Test
    fun staleIndexRefusesDeltasUntilFolded() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")
        harness.index.markStale()

        val delta = IndexDelta()
        harness.addFile(delta, download, "ignored.txt", size = 1, mtime = 1)
        assertFalse(harness.index.applyDelta(delta))
        assertTrue(harness.index.isStale())
        harness.fold()
        assertFalse(harness.index.isStale())
        assertSame("折叠后", harness)
    }

    @Test
    fun foldDropsTheTailAndRebuildsFromTheDatabase() {
        val harness = Harness().start()
        val download = harness.roots.getValue("download")

        val delta = IndexDelta()
        for (i in 0 until 100) harness.addFile(delta, download, "many-$i.log", size = 1, mtime = 1)
        assertTrue(harness.index.applyDelta(delta))
        assertTrue(harness.index.publishedSnapshot().rowCount > harness.index.publishedSnapshot().baseN)

        harness.fold()
        assertNull("折叠之后不再有增量尾巴", harness.index.publishedSnapshot().delta)
        assertSame("折叠重建", harness)
    }

    // ---------- 代次递增 ----------

    @Test
    fun generationAdvancesOnEveryPublication() {
        val harness = Harness().start()
        val start = harness.index.generation()
        val download = harness.roots.getValue("download")

        val first = IndexDelta()
        harness.addFile(first, download, "gen-1.txt", size = 1, mtime = 1)
        assertTrue(harness.index.applyDelta(first))
        val afterDelta = harness.index.generation()
        assertTrue("增量之后代次必须前进", afterDelta > start)

        harness.fold()
        assertTrue("折叠之后代次必须前进", harness.index.generation() > afterDelta)
        assertSame("代次", harness)
    }
}

