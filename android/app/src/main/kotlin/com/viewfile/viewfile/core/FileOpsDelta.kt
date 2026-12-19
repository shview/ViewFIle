package com.viewfile.viewfile.core

/**
 * 界面上的文件操作（重命名 / 移动 / 删除）提交之后，这次真正改到的行怎么落到内存索引上。
 *
 * 这里只做「计划」：把操作的副作用整理成一个 [IndexDelta]，或者判定这次表达不了、
 * 让调用方置脏等下一次折叠。全部是纯函数（不碰数据库、不碰索引），所以能单独测。
 *
 * 为什么改名/移动是「删旧行 + 插新行」：内存索引里的名字和父行都在冻结的 base 数组里，
 * 就地改一个已发布的行会污染正被读的快照（导出会话、桌面取帧都会钉住旧快照）。
 * 数据库这边改的是同一行（`UPDATE ... SET name=?` / `parent_id=?`，id 不变），
 * 所以增量里「删掉 id」和「追加同一个 id」是同一次提交里的两步：
 * 删除按上一代快照解析（不会碰到本批刚追加的行），随后 `tailById` 指向新的尾部行。
 *
 * 目录改名/移动会把整棵子树重新追加一遍（父行在批内、按层序，`SearchIndex.applyDelta`
 * 要求父行排在子行前面）。子树超过阈值时不再逐行搬，直接回退到整份折叠。
 */
internal object FileOpsDelta {
    /** 变更之后那一行的样子（id 不变，名字、父行、大小、时间可能变过）。 */
    internal data class RowInfo(
        val entryId: Long,
        val parentId: Long,
        val name: String,
        val isDir: Boolean,
        val size: Long,
        val mtime: Long,
        /** 目录的完整路径（改名/移动之后的新路径）；文件传 null。 */
        val path: String? = null,
    )

    /** 已经删掉的一行；目录代表整棵子树。 */
    internal data class Gone(val entryId: Long, val isDir: Boolean, val path: String)

    internal sealed interface Plan {
        /** 增量吃下了，调用方把这批变化交给 `Engine.applyFileOpsDelta`。 */
        data class Apply(val delta: IndexDelta) : Plan

        /** 表达不了：调用方 `Engine.foldIndexLater(...)`，等下一次读之前的折叠。 */
        data class Fallback(val reason: String) : Plan
    }

    /**
     * 一次能重新追加多少个行。索引行数未知（0）时按最保守的 1 算（只有单行能走增量）。
     * 比例和 `DeltaLimits` 的尾部阈值同一档（行数的 1/8，至少 4096 行以下的小目录都行）。
     */
    internal fun subtreeLimit(indexRows: Int): Int {
        if (indexRows <= 0) return 1
        return maxOf(64, indexRows / 8)
    }

    /**
     * 重命名或移动同一行（目录会带上整棵子树）。[rows] 必须是父行在前、子行在后的层序，
     * 第一行是被改的那一行本身。[indexRows] 是当前索引的活条目数，用来定阈值。
     */
    internal fun replace(rows: List<RowInfo>, indexRows: Int, what: String): Plan {
        if (rows.isEmpty()) return Plan.Fallback("$what: 找不到这一行")
        if (rows.first().entryId <= 0L) return Plan.Fallback("$what: 找不到这一行的 id")
        val limit = subtreeLimit(indexRows)
        if (rows.size > limit) {
            return Plan.Fallback("$what: 子树 ${rows.size} 行超过增量上限 $limit")
        }
        val ids = HashSet<Long>(rows.size * 2)
        for (row in rows) {
            if (!ids.add(row.entryId)) return Plan.Fallback("$what: 子树里有重复的 id")
            if (row.isDir && row.path == null) return Plan.Fallback("$what: 目录行没有新路径")
        }
        val delta = IndexDelta()
        for (row in rows) {
            // 旧行先记墓碑：解析时用的是上一代快照，不会碰到本批刚追加的行。
            delta.removed.add(row.entryId)
            delta.add(row.entryId, row.parentId, row.name, row.isDir, row.size, row.mtime, row.path)
        }
        return Plan.Apply(delta)
    }

    /**
     * 删除一批已经删掉的条目：文件是单行墓碑，目录是整棵子树墓碑。
     * 子树规模由 `SearchIndex.applyDelta` 按墓碑阈值判断（太大就回退到折叠）。
     */
    internal fun delete(gone: List<Gone>): Plan {
        val entries = gone.filter { it.entryId > 0L }
        if (entries.isEmpty()) return Plan.Fallback("删除: 没有解析到任何行")
        val delta = IndexDelta()
        for (entry in entries) {
            if (entry.isDir) delta.removedSubtrees.add(entry.entryId)
            else delta.removed.add(entry.entryId)
        }
        return Plan.Apply(delta)
    }
}
