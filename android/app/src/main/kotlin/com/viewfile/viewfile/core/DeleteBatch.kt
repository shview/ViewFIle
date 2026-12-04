package com.viewfile.viewfile.core

/**
 * 同一批删除的进度。
 *
 * 目录先删掉之后，它的后代必然已经不在了。特权删除对解析不了的路径按失败处理，
 * 所以这些后代不能再逐个去删，直接算作已删除。
 */
internal class DeleteBatch {
    private val removedDirs = ArrayList<String>()

    /** 它的某个上级目录已经在这一批里删掉了。 */
    fun alreadyGone(path: String): Boolean = removedDirs.any { path.startsWith("$it/") }

    /** [removed] 为 true 表示这个路径是一个已经删掉的目录。 */
    fun record(path: String, removed: Boolean) {
        if (removed) removedDirs.add(path)
    }
}
