package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.zip.GZIPInputStream

/**
 * 界面上的文件操作（重命名 / 移动 / 删除）走增量索引之后，必须与「同内容整份重建」逐项一致。
 *
 * 生产的顺序是：先改库（FileOps），再按**变更之后**的行状态规划增量（`FileOpsDelta`），
 * 最后交给 `SearchIndex.applyDelta`。这里用一个假数据库复刻同样的顺序：
 * 每一步都先改假库、再调规划、再应用增量，然后与 `buildFromRows` 的重建结果比对。
 */
class FileOpsDeltaTest {
    private class Row(
        val id: Long,
        val parent: Long,
        val name: String,
        val dir: Boolean,
        val size: Long,
        val mtime: Long,
    )

    private class Fake {
        val byId = LinkedHashMap<Long, Row>()
        private var nextId = 100L

        fun add(parent: Long, name: String, dir: Boolean, size: Long, mtime: Long, id: Long = -1): Row {
            val use = if (id > 0) id else nextId++
            if (id > 0) nextId = maxOf(nextId, id + 1)
            val row = Row(use, parent, name, dir, if (dir) 0 else size, mtime)
            byId[use] = row
            return row
        }

        fun rename(id: Long, newName: String) {
            val old = byId.getValue(id)
            byId[id] = Row(old.id, old.parent, newName, old.dir, old.size, old.mtime)
        }

        fun move(id: Long, newParent: Long, newName: String) {
            val old = byId.getValue(id)
            byId[id] = Row(old.id, newParent, newName, old.dir, old.size, old.mtime)
        }

        fun remove(id: Long) {
            byId.remove(id)
        }

        fun removeSubtree(id: Long) {
            for (gone in subtreeIds(id)) byId.remove(gone)
        }

        /** 层序（父行在前、子行在后），和 `FileOps.subtreeRowsForDelta` 的查询顺序一致。 */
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

        fun rows(): List<SearchIndex.BuildRow> =
            byId.values.sortedBy { it.id }.map {
                SearchIndex.BuildRow(it.id, it.parent, it.name, it.dir, it.size, it.mtime)
            }

        fun idOf(parent: Long, name: String): Long =
            byId.values.first { it.parent == parent && it.name == name }.id
    }

    /** 复刻 `FileOps.applyRowDelta`：按变更后的库状态取子树行，父行在前。 */
    private fun planReplace(fake: Fake, id: Long, indexRows: Int, what: String = "测试"): FileOpsDelta.Plan {
        val nodes = fake.subtreeIds(id)
        // 子树之外的那一级目录：只有子树根节点会用到它（其余节点的父行都在子树里）。
        val rootParentPath = fake.path(id).substringBeforeLast('/').ifEmpty { "/" }
        val inTree = nodes.toHashSet()
        val paths = HashMap<Long, String>()
        fun pathOf(nodeId: Long): String {
            paths[nodeId]?.let { return it }
            val row = fake.byId.getValue(nodeId)
            val path = if (row.parent !in inTree) {
                if (rootParentPath.endsWith("/")) rootParentPath + row.name
                else "$rootParentPath/${row.name}"
            } else {
                pathOf(row.parent) + "/" + row.name
            }
            paths[nodeId] = path
            return path
        }
        val rows = nodes.map { nodeId ->
            val row = fake.byId.getValue(nodeId)
            FileOpsDelta.RowInfo(
                entryId = row.id,
                parentId = row.parent,
                name = row.name,
                isDir = row.dir,
                size = row.size,
                mtime = row.mtime,
                path = if (row.dir) pathOf(row.id) else null,
            )
        }
        return FileOpsDelta.replace(rows, indexRows, what)
    }

    private class Harness {
        val db = Fake()
        val index = SearchIndex()
        val storage: Long
        val download: Long
        val dcim: Long
        val docs: Long

        init {
            var current = 0L
            for (name in listOf("storage", "emulated", "0")) {
                current = db.add(current, name, dir = true, size = 0, mtime = 0).id
            }
            storage = current
            download = db.add(storage, "Download", dir = true, size = 0, mtime = 10).id
            dcim = db.add(storage, "DCIM", dir = true, size = 0, mtime = 20).id
            docs = db.add(storage, "Documents", dir = true, size = 0, mtime = 30).id
            db.add(download, "Log.txt", dir = false, size = 32, mtime = 100)
            db.add(download, "MÜNCHEN.pdf", dir = false, size = 2048, mtime = 200)
            db.add(download, "photo.jpg", dir = false, size = 8192, mtime = 500)
            val batch = db.add(download, "批次", dir = true, size = 0, mtime = 40).id
            db.add(batch, "a.txt", dir = false, size = 4, mtime = 41)
            db.add(batch, "b.txt", dir = false, size = 5, mtime = 42)
            val deep = db.add(batch, "深", dir = true, size = 0, mtime = 43).id
            db.add(deep, "c.txt", dir = false, size = 6, mtime = 44)
            db.add(dcim, "IMG_0001.jpg", dir = false, size = 16384, mtime = 600)
            index.publish(index.buildFromRows(db.rows()))
        }

        fun applyPlan(plan: FileOpsDelta.Plan, oldDirPath: String? = null): Boolean {
            when (plan) {
                is FileOpsDelta.Plan.Fallback -> error("plan refused: ${plan.reason}")
                is FileOpsDelta.Plan.Apply -> {
                    if (oldDirPath != null) index.pruneDirMaps(oldDirPath)
                    return index.applyDelta(plan.delta)
                }
            }
        }
    }

    private data class Case(
        val query: String,
        val scopes: List<String>?,
        val hideDot: Boolean = false,
        val caseSensitive: Boolean = false,
    )

    private fun assertSame(label: String, h: Harness) {
        val ref = SearchIndex()
        ref.publish(ref.buildFromRows(h.db.rows()))
        assertEquals("$label: 条目数", ref.size(), h.index.size())
        assertEquals("$label: 目录列表", ref.directoryPaths().sorted(), h.index.directoryPaths().sorted())
        for (path in ref.directoryPaths()) {
            assertEquals("$label: 统计 $path", ref.statsFor(path), h.index.statsFor(path))
        }
        val cases = listOf(
            Case("", listOf("/storage/emulated/0")),
            Case("", listOf("/storage/emulated/0/Download")),
            Case("", listOf("/storage/emulated/0/Download/批次")),
            Case("", null),
            Case("txt", null),
            Case("log", listOf("/storage/emulated/0/Download")),
            Case("MÜNCHEN", null),
            Case("münchen", null),
            Case("MÜNCHEN", null, caseSensitive = true),
            Case(".txt", listOf("/storage/emulated/0/Download"), hideDot = true),
        )
        for (case in cases) {
            val mine = h.index.queryResult(case.query, Int.MAX_VALUE, case.scopes, null,
                case.hideDot, case.caseSensitive)
            val theirs = ref.queryResult(case.query, Int.MAX_VALUE, case.scopes, null,
                case.hideDot, case.caseSensitive)
            assertEquals("$label: 命中数 $case", theirs.totalBeforeLimit, mine.totalBeforeLimit)
            val mineSigs = h.index.hitsOf(mine, 0, Int.MAX_VALUE)
                .map { Triple(h.index.nameOf(it), h.index.pathOf(it), h.index.sizeOf(it)) }
            val theirSigs = ref.hitsOf(theirs, 0, Int.MAX_VALUE)
                .map { Triple(ref.nameOf(it), ref.pathOf(it), ref.sizeOf(it)) }
            assertEquals("$label: 命中顺序 $case",
                theirSigs.map { it.first.lowercase() }, mineSigs.map { it.first.lowercase() })
            assertEquals("$label: 命中内容 $case", theirSigs.sortedBy { it.second }, mineSigs.sortedBy { it.second })
            assertEquals("$label: pathsOf $case", ref.pathsOf(theirs), h.index.pathsOf(mine))
        }
        // 桌面 full 帧：行按 id 映射比较（base 行在前、尾部行在后，行序本身不作要求）。
        val mineFrame = frameLines(h.index)
        val theirFrame = frameLines(ref)
        assertEquals("$label: 帧头", theirFrame.first(), mineFrame.first())
        assertEquals("$label: 帧尾", theirFrame.last(), mineFrame.last())
        val mineRows = mineFrame.subList(1, mineFrame.size - 1).sorted()
        val theirRows = theirFrame.subList(1, theirFrame.size - 1).sorted()
        assertEquals("$label: 帧行数", theirRows.size, mineRows.size)
        assertEquals("$label: 帧内容", theirRows, mineRows)
        assertEquals("$label: 帧行数=活条目数", h.index.size(), mineRows.size)
    }

    private fun frameLines(index: SearchIndex): List<String> {
        val frame = DesktopIndexFrame("full", "epoch", 0, entries = index.size(), snap = index.publishedSnapshot())
        val bytes = ByteArrayOutputStream()
        DesktopIndexWire.write(bytes, frame)
        return GZIPInputStream(ByteArrayInputStream(bytes.toByteArray()))
            .bufferedReader(Charsets.UTF_8).use { it.readLines() }
    }

    // ---------- 用例 ----------

    @Test
    fun renamingOneFileGoesIncremental() {
        val h = Harness()
        val id = h.db.idOf(h.download, "Log.txt")
        h.db.rename(id, "日志.txt")
        assertTrue(h.applyPlan(planReplace(h.db, id, h.index.size(), "重命名")))
        assertEquals("/storage/emulated/0/Download/日志.txt", h.index.pathOf(
            h.index.hitsOf(h.index.queryResult("日志", 10, listOf("/storage/emulated/0/Download")), 0, 1).first()
        ))
        assertSame("单文件重命名", h)
    }

    @Test
    fun renamingTheSameFileTwiceStaysConsistent() {
        val h = Harness()
        val id = h.db.idOf(h.download, "Log.txt")
        h.db.rename(id, "日志.txt")
        assertTrue(h.applyPlan(planReplace(h.db, id, h.index.size(), "重命名")))
        // 第二次改名：这一行上一代已经是尾部行，增量必须能接着覆盖它。
        h.db.rename(id, "记录.txt")
        assertTrue(h.applyPlan(planReplace(h.db, id, h.index.size(), "重命名")))
        assertSame("连续两次重命名", h)
    }

    @Test
    fun renamingADirectoryCarriesItsSubtree() {
        val h = Harness()
        val id = h.db.idOf(h.download, "批次")
        val oldPath = h.db.path(id)
        h.db.rename(id, "归档")
        val plan = planReplace(h.db, id, h.index.size(), "重命名目录")
        assertTrue("小目录应走增量", plan is FileOpsDelta.Plan.Apply)
        assertTrue(h.applyPlan(plan, oldPath))
        assertEquals((id).let { h.db.path(it) }, "/storage/emulated/0/Download/归档")
        assertSame("目录重命名（含子树）", h)
    }

    @Test
    fun movingAFileIntoAnotherDirectory() {
        val h = Harness()
        val id = h.db.idOf(h.download, "photo.jpg")
        h.db.move(id, h.docs, "photo.jpg")
        assertTrue(h.applyPlan(planReplace(h.db, id, h.index.size(), "移动")))
        assertSame("跨目录移动文件", h)
    }

    @Test
    fun movingADirectoryWithChildren() {
        val h = Harness()
        val id = h.db.idOf(h.download, "批次")
        val oldPath = h.db.path(id)
        h.db.move(id, h.docs, "批次")
        val plan = planReplace(h.db, id, h.index.size(), "移动目录")
        assertTrue(plan is FileOpsDelta.Plan.Apply)
        assertTrue(h.applyPlan(plan, oldPath))
        assertSame("跨目录移动目录（含子树）", h)
    }

    @Test
    fun deletingOneFile() {
        val h = Harness()
        val id = h.db.idOf(h.download, "Log.txt")
        val plan = FileOpsDelta.delete(listOf(FileOpsDelta.Gone(id, isDir = false, "/storage/emulated/0/Download/Log.txt")))
        h.db.remove(id)
        assertTrue(h.applyPlan(plan))
        assertSame("删除单文件", h)
    }

    @Test
    fun deletingAWholeDirectory() {
        val h = Harness()
        val id = h.db.idOf(h.download, "批次")
        val path = h.db.path(id)
        val plan = FileOpsDelta.delete(listOf(FileOpsDelta.Gone(id, isDir = true, path)))
        h.db.removeSubtree(id)
        // 生产里 removeRows 会顺手把旧路径从内存目录表摘掉。
        h.index.pruneDirMaps(path)
        assertTrue(h.applyPlan(plan))
        assertEquals(emptyList<String>(), h.index.directoryPaths().filter { it.startsWith("$path/") })
        assertSame("删除整个目录", h)
    }

    @Test
    fun batchDeleteSkipsEntriesThatWereAlreadyGone() {
        val h = Harness()
        val fileId = h.db.idOf(h.download, "Log.txt")
        val dirId = h.db.idOf(h.dcim, "IMG_0001.jpg")
        val plan = FileOpsDelta.delete(
            listOf(
                // 已经不存在的条目：路经解析不出 id，生产里传的是 -1。
                FileOpsDelta.Gone(-1L, isDir = false, "/storage/emulated/0/Download/已消失.txt"),
                FileOpsDelta.Gone(fileId, isDir = false, "/storage/emulated/0/Download/Log.txt"),
                FileOpsDelta.Gone(dirId, isDir = false, "/storage/emulated/0/DCIM/IMG_0001.jpg"),
            )
        )
        h.db.remove(fileId)
        h.db.remove(dirId)
        assertTrue(h.applyPlan(plan))
        assertSame("批量删除（含已消失条目）", h)
    }

    @Test
    fun oversizedSubtreesFallBackToFolding() {
        // 纯决策测试：行数只有 20，阈值是 max(64, 20/8) = 64，65 行的子树必须回退。
        val rows = (0 until 65).map { i ->
            FileOpsDelta.RowInfo(
                entryId = 1000L + i,
                parentId = if (i == 0) 5L else 1000L + i - 1,
                name = "n$i",
                isDir = true,
                size = 0,
                mtime = 0,
                path = "/root/n$i",
            )
        }
        val plan = FileOpsDelta.replace(rows, indexRows = 20, what = "重命名目录")
        assertTrue(plan is FileOpsDelta.Plan.Fallback)
        assertEquals(FileOpsDelta.subtreeLimit(20), 64)
        assertTrue((plan as FileOpsDelta.Plan.Fallback).reason.contains("超过增量上限"))

        // 同一批 64 行以内则照常走增量。
        val fits = FileOpsDelta.replace(rows.take(64), indexRows = 20, what = "重命名目录")
        assertTrue(fits is FileOpsDelta.Plan.Apply)
    }

    @Test
    fun addingARowThatIsStillAliveIsRefusedInsteadOfDuplicated() {
        val h = Harness()
        val id = h.db.idOf(h.download, "Log.txt")
        val delta = IndexDelta()
        // 没有先删除就追加同一个 id：增量必须拒绝（否则一个 id 会活两份）。
        delta.add(id, h.download, "Log.txt", isDir = false, size = 32, mtime = 100)
        assertFalse(h.index.applyDelta(delta))
        assertSame("重复追加被拒", h)
    }
}
