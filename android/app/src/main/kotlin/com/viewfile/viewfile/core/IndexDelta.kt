package com.viewfile.viewfile.core

/**
 * 一次同步提交给内存索引带来的变化。数据库是账本，这里只描述这次事务真正改了哪些行：
 * 能被这份增量精确表达的变化才走增量；表达不了（超过阈值、无法定位父行、批量操作）时由
 * 调用方置脏，等消费者真正要读的时候再整份重建（见 `SearchIndex.applyDelta`）。
 *
 * 改名在数据库里是「旧行删除 + 新行插入」，所以这里也没有改名操作：删除旧 id、追加新行。
 * 类型变化（文件 ↔ 目录）同理。
 */
internal class IndexDelta {
    /**
     * 新插入的行。[parentId] 是数据库里的父 id（0 = 根）。
     * [path] 只有目录行需要：增量更新目录映射时直接用，省掉沿 parent 链重建路径。
     */
    internal class Row(
        val entryId: Long,
        val parentId: Long,
        val name: String,
        val isDir: Boolean,
        val size: Long,
        val mtime: Long,
        val path: String? = null,
    )

    val added = ArrayList<Row>()

    /** `[entryId, size, mtime]`：行本身还在，只更新大小/时间。 */
    val updated = ArrayList<LongArray>()

    /** 单行删除（文件，或被改名、改类型替换掉的旧行）。 */
    val removed = ArrayList<Long>()

    /** 整棵子树的删除，给的是子树根目录的行 id。 */
    val removedSubtrees = ArrayList<Long>()

    fun isEmpty(): Boolean =
        added.isEmpty() && updated.isEmpty() && removed.isEmpty() && removedSubtrees.isEmpty()

    fun changeCount(): Int = added.size + updated.size + removed.size + removedSubtrees.size

    fun add(
        entryId: Long,
        parentId: Long,
        name: String,
        isDir: Boolean,
        size: Long,
        mtime: Long,
        path: String? = null,
    ) = added.add(Row(entryId, parentId, name, isDir, if (isDir) 0 else size, mtime, path))

    fun update(entryId: Long, size: Long, mtime: Long) = updated.add(longArrayOf(entryId, size, mtime))
}

/**
 * 折叠（整份重建）阈值。尾部行、墓碑、覆盖记录都按代次累加，攒到一定量就折叠一次，
 * 免得增量结构本身变成负担。默认值是按 44 万条这一档量的，测试可以调小。
 */
internal data class DeltaLimits(
    /** 尾部行上限：max(maxTail, 行数/8)。 */
    val maxTail: Int = 65_536,
    /** 墓碑上限：max(maxTombstones, 行数/16)。 */
    val maxTombstones: Int = 8_192,
    /** 覆盖记录上限：行数的这个比例。 */
    val maxOverrideRatio: Double = 0.10,
    /** 一代增量最多活这么久；超过就折叠，避免长时间不折叠时的碎片与漂移。 */
    val maxAgeMs: Long = 24L * 60 * 60 * 1000,
)
