package com.viewfile.viewfile.core

/**
 * 「这个文件/目录为什么没被索引」的判定。
 *
 * 输入是调用方已经查到的几个事实（存不存在、读不读得到、在不在索引、父目录在不在索引、
 * 索引范围允不允许、深度够不够），这里只做顺序判定，不碰数据库、不碰文件系统——所以
 * 可以单测，也不会因为诊断把主线程卡住。
 *
 * 判定顺序：不存在 → 读不到 → 被范围规则排除 → 超过深度 → 在索引 / 父目录在索引 / 都不在。
 */
internal fun diagnosePathCore(
    path: String,
    exists: Boolean,
    readable: Boolean,
    isDir: Boolean,
    inIndex: Boolean,
    parentInIndex: Boolean,
    allowedByScope: Boolean,
    scopeReason: String?,
    withinDepth: Boolean,
): Map<String, Any?> {
    val (verdict, hint) = when {
        !exists -> "missing" to "这个路径现在不存在（可能已被删除或改名）"
        !readable -> "no_permission" to
            "当前特权层级读不到它；Shizuku 只能到 Android/data，/data/data 需要 root"
        !allowedByScope -> "excluded" to
            (scopeReason ?: "被索引范围的排除规则挡掉了")
        !withinDepth -> "too_deep" to
            "超出当前深度索引范围（打开「深度索引 /data/data」或重建索引后才会收录）"
        inIndex -> "indexed" to "在索引里（目录行存在）"
        parentInIndex -> "parent_indexed" to
            (if (isDir) "在索引里（目录行存在）" else "父目录在索引里；文件随父目录的列举进索引，"
                + "刚创建的要等一次同步")
        else -> "parent_not_indexed" to
            "父目录也不在索引里：要么在索引范围之外，要么这一片只能靠周期性全量发现（最多 5 分钟）"
    }
    return mapOf(
        "path" to path,
        "verdict" to verdict,
        "hint" to hint,
        "exists" to exists,
        "isDir" to isDir,
        "readable" to readable,
        "inIndex" to inIndex,
        "parentInIndex" to parentInIndex,
        "withinScope" to allowedByScope,
        "withinDepth" to withinDepth,
    )
}
