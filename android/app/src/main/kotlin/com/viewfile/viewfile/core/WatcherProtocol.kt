package com.viewfile.viewfile.core

internal object WatcherProtocol {
    const val MAX_WATCH = 200000

    /** fanotify 只 mark 挂载点，数量很少；这个上限只是防御异常输入。 */
    const val MAX_FAN_MARKS = 64
    const val READY_TIMEOUT_MS = 5000L

    /**
     * fanotify 单点监听要 mark 的挂载点。第一个必须是 /data：索引里 4.6 万个
     * 「不在 inotify 清单里」的目录绝大多数在 /data 下（/data/data、/data/media/0、
     * /data/local/tmp）。后面几个是可选分区，设备上没有时会 mark 失败并被跳过，
     * 那种情况由 [coversExpected] 的「至少装上一个」规则接受。
     * 共享存储（FUSE 挂载）排在最后：能 mark 上就多一条事件源，mark 不上也不影响其余。
     */
    val FAN_MARK_ROOTS =
        listOf("/data", "/system", "/vendor", "/product", "/odm", "/storage/emulated/0")

    private const val READY_PREFIX = "R"
    private const val DIRTY_PREFIX = "D"
    private const val PATH_PREFIX = "F"
    private const val MODE_FAN = "fan"
    private const val MODE_INOTIFY = "inotify"

    /** 原生监听的两种形态：逐目录 inotify，或挂载点级的单点 fanotify。 */
    enum class WatchMode { INOTIFY, FANOTIFY }

    /**
     * 首行握手：[requested] 是喂进去的清单条数，[installed] 是真正装上的条数。
     * 旧版辅助进程只发 `R <requested> <installed>`，缺省按 inotify 解释；
     * fanotify 模式多发一个 `fan` 字段。
     */
    data class Ready(
        val requested: Int,
        val installed: Int,
        val mode: WatchMode = WatchMode.INOTIFY,
    )

    fun parseReady(line: String?): Ready? {
        if (line == null) return null
        val parts = line.split(' ')
        if (parts[0] != READY_PREFIX || parts.size !in 3..4) return null
        val requested = parts[1].toIntOrNull() ?: return null
        val installed = parts[2].toIntOrNull() ?: return null
        if (requested < 0 || installed < 0) return null
        if (parts.size == 3) return Ready(requested, installed, WatchMode.INOTIFY)
        // 不认识的第三字段一律拒绝：宁可退回 inotify，也不要按错误语义解释事件流。
        val mode = when (parts[3]) {
            MODE_FAN -> WatchMode.FANOTIFY
            MODE_INOTIFY -> WatchMode.INOTIFY
            else -> return null
        }
        return Ready(requested, installed, mode)
    }

    /**
     * 辅助进程装了 [Ready.installed] 个目录，其中少数可能因为 inotify 配额被别的进程占走、
     * 或者目录在列举和安装之间消失而装不上。缺口很小时仍接受这份监听：装上的那些目录照样
     * 有事件，没装上的由周期性的全量发现覆盖。要求逐个目录都装上，会让配额紧张时整份监听
     * 被丢掉，然后每几十秒重新装一遍三万个监听，既没有事件又白白耗电。
     */
    private fun coverageTolerance(expected: Int): Int = maxOf(4, expected / 16)

    fun coversExpected(expected: Int, ready: Ready): Boolean {
        return when (ready.mode) {
            WatchMode.INOTIFY -> {
                if (expected !in 0..MAX_WATCH) return false
                if (ready.requested != expected) return false
                if (ready.installed <= 0 || ready.installed > expected) return false
                expected - ready.installed <= coverageTolerance(expected)
            }
            // fanotify：清单是挂载点，设备上不存在的分区（/odm 之类）装不上是正常的，
            // 所以只要求「清单条数对得上、且至少 mark 上一个挂载点」。一个都 mark 不上时
            // 说明这条路径在这台机器上没用，退回 inotify。
            WatchMode.FANOTIFY -> expected in 1..MAX_FAN_MARKS &&
                ready.requested == expected &&
                ready.installed in 1..expected
        }
    }

    fun prioritizeDirectories(
        paths: List<String>,
        hotPaths: Set<String>,
        maxWatches: Int,
        isShared: (String) -> Boolean,
    ): List<String> {
        if (maxWatches <= 0) return emptyList()
        val selected = LinkedHashSet<String>()
        fun collect(predicate: (String) -> Boolean) {
            for (path in paths) {
                if (selected.size >= maxWatches) return
                // The native input protocol is one absolute path per line.
                if (path.any { it == '\n' || it == '\r' }) continue
                if (predicate(path) && WatcherEventFilter.shouldTriggerSync(path)) selected.add(path)
            }
        }
        collect { it in hotPaths }
        collect(isShared)
        collect { true }
        return selected.toList()
    }

    /** 解析 native 的 0-based 目录序号；任何非精确格式或越界值都拒绝。 */
    fun parseDirtyOrdinal(line: String, directoryCount: Int): Int? {
        val parts = line.split(' ')
        if (parts.size != 2 || parts[0] != DIRTY_PREFIX) return null
        val ordinal = parts[1].toIntOrNull() ?: return null
        return ordinal.takeIf { it >= 0 && it < directoryCount }
    }

    /**
     * 喂给辅助进程的 fanotify 清单：模式声明、挂载点、结束标记。
     * 纯字符串生成，方便测试（对照 PrivilegedBatchListing 的脚本生成测试）。
     * 不合法（非绝对路径、含换行）的挂载点直接丢掉，不让它污染行协议。
     */
    fun fanFeedLines(roots: List<String> = FAN_MARK_ROOTS): List<String> =
        listOf("MODE fan") +
            roots.filter { root -> root.startsWith("/") && root.none { it == '\n' || it == '\r' } } +
            listOf(".")

    /**
     * 解析 fanotify 事件 `F <绝对路径>`。路径可以带空格（只按前两个字符切），
     * 但不能带换行或控制字符——那会破坏行协议，辅助进程已经把它们过滤掉了，
     * 这里再拒一次。
     */
    fun parseDirtyPath(line: String): String? {
        if (!line.startsWith("$PATH_PREFIX ")) return null
        val path = line.substring(PATH_PREFIX.length + 1)
        if (path.length < 2 || path.length > 4096) return null
        if (!path.startsWith("/")) return null
        if (path.any { it == '\n' || it == '\r' || it.code < 0x20 }) return null
        return path
    }
}

/**
 * fanotify 报上来的是「受影响的路径」：可能是文件、可能是目录，也可能已经被删掉。
 * 这里把它变成「该标脏的目录」：
 *
 *  * 先把 PID 1 命名空间里的原始路径（/data/media/0/…）映射回索引里的显示路径；
 *  * 然后沿 parent 链往上找第一个在索引里的目录——文件命中它的父目录，已删除的目录命中最
 *    近的存活祖先；
 *  * 一个祖先都不在索引里（不在索引范围内）就返回 null，交给周期性全量发现，不要用
 *    null（整范围）把一次无关事件放大成一次全量同步。
 */
internal fun resolveFanDirtyDirectory(
    rawPath: String,
    indexedDirectory: (String) -> Boolean,
    parentOf: (String) -> String?,
): String? {
    var candidate = fanPathToDisplay(rawPath) ?: return null
    while (true) {
        if (indexedDirectory(candidate)) return candidate
        candidate = parentOf(candidate) ?: return null
    }
}

/** PID 1 命名空间里的原始路径 → 索引里的显示路径；不在索引范围的前缀返回 null。 */
internal fun fanPathToDisplay(rawPath: String): String? {
    val trimmed = rawPath.trimEnd('/')
    if (trimmed.length < 2 || !trimmed.startsWith("/")) return null
    if (trimmed.any { it == '\n' || it == '\r' || it.code < 0x20 }) return null
    val display = when {
        trimmed == "/data/media/0" -> "/storage/emulated/0"
        trimmed.startsWith("/data/media/0/") ->
            "/storage/emulated/0" + trimmed.removePrefix("/data/media/0")
        else -> trimmed
    }
    return display.takeIf(::isIndexedMount)
}

/** 只认索引覆盖的挂载点；/apex、/mnt 等旁支不参与索引，收到也不该触发同步。 */
private fun isIndexedMount(path: String): Boolean {
    val roots = WatcherProtocol.FAN_MARK_ROOTS
    for (root in roots) {
        if (path == root || path.startsWith("$root/")) return true
    }
    // 共享存储的显示路径映射自 /data/media/0，挂在 /storage 下而不在 mark 列表里。
    return path == "/storage/emulated/0" || path.startsWith("/storage/emulated/0/")
}

/** 只忽略 ViewFile 自身数据库目录；其他应用目录仍是索引功能的有效输入。 */
internal object WatcherEventFilter {
    private const val PACKAGE_NAME = "com.viewfile.viewfile"

    fun shouldTriggerSync(dirtyDirectory: String): Boolean =
        !isOwnDatabaseDirectory(dirtyDirectory)

    fun isOwnDatabaseDirectory(path: String): Boolean {
        val normalized = path.trimEnd('/')
        val legacy = "/data/data/$PACKAGE_NAME/databases"
        val userZero = "/data/user/0/$PACKAGE_NAME/databases"
        return normalized == legacy || normalized.startsWith("$legacy/") ||
                normalized == userZero || normalized.startsWith("$userZero/")
    }
}
