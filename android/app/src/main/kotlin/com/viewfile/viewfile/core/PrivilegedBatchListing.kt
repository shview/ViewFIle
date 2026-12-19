package com.viewfile.viewfile.core

internal data class SyncChild(val name: String, val dir: Boolean, val size: Long, val mtime: Long)
internal data class SyncListing(val path: String, val mtime: Long, val children: List<SyncChild>)

/**
 * @param missing 请求时已经不在、或已经不是目录的路径。父目录的列举是删除的依据。
 * @param unstable 列举期间自己还在变的目录：这一轮不作数，调用方决定是否再排一次。
 */
internal data class PrivilegedListings(
    val listings: List<SyncListing>,
    val missing: List<String>,
    val unstable: List<String> = emptyList(),
)

/** 分节记录的路径：不带斜杠，不会和任何真实路径重名。 */
internal const val PRIVILEGED_SECTION_PATH = "viewfile-privileged-section"
internal val PRIVILEGED_SECTION_TYPES =
    listOf("viewfile-section-before", "viewfile-section-children", "viewfile-section-after")

/**
 * 一次调用列出一批特权目录，目录用 `set --` 作为位置参数传入（每批一次 su，不再是每个目录一套脚本）。
 * 输出分三段，每段以一条分节记录开头：
 * before    每个请求目录一条探针记录，类型字段是 `<%F>.<%y>`（带纳秒的修改时间），
 *           大小字段是 inode，修改时间是秒；
 * children  此刻仍是目录的那些请求目录的直接子项；
 * after     再探一遍同样的目录。前后两条探针不一样的，列举期间变过，不算数。
 * 没有参数时不跑管道：`printf '%s\0'` 不带参数会吐出一个孤立的 NUL，xargs 会当成一个空路径。
 */
internal fun privilegedBatchListingCommand(
    area: Area,
    rawDirs: List<String>,
    scope: IndexScope = IndexScope.DEFAULT,
): String {
    require(rawDirs.isNotEmpty())
    fun section(index: Int) =
        "printf 'B1\\n%s\\0${PRIVILEGED_SECTION_TYPES[index]}|0|0\\n' ${shq(PRIVILEGED_SECTION_PATH)}"
    fun probe() = "if [ \"\$#\" -gt 0 ]; then printf '%s\\0' \"\$@\" | " +
        "/system/bin/xargs -0 -r -n ${RootBinaryRecordParser.MAX_BATCH} " +
        "/system/bin/sh -c ${shq(rootBatchStatScript(ROOT_PROBE_STAT_FORMAT))} viewfile-probe " +
        "|| exit 1; fi"
    return "set -- ${rawDirs.joinToString(" ", transform = ::shq)}; " +
        "set -o pipefail || exit 1; " +
        section(0) + "; " + probe() + "; " +
        // 只留下此刻确实是目录的请求路径；已经不在的由 before 段交代。
        "n=\$#; for d in \"\$@\"; do [ -d \"\$d\" ] && [ ! -L \"\$d\" ] && set -- \"\$@\" \"\$d\"; done; " +
        "shift \"\$n\"; " +
        section(1) + "; " +
        "if [ \"\$#\" -gt 0 ]; then /system/bin/find \"\$@\" -mindepth 1 -maxdepth 1 " +
        rootPruneExpression(scope.rawExclusions(area)) + "\\( -type d -o -type f \\) -print0 | " +
        "/system/bin/xargs -0 -r -n ${RootBinaryRecordParser.MAX_BATCH} " +
        "/system/bin/sh -c ${shq(rootBatchStatScript())} viewfile-stat || exit 1; fi; " +
        section(2) + "; " + probe()
}

/** 只收齐了 before、children、after 三段、且前后探针一致的目录。 */
internal class PrivilegedBatchListingParser(
    private val requested: Set<String>,
    private val displayOf: (String) -> String,
) {
    private class Probe(val stamp: String, val mtimeMs: Long)

    private val before = LinkedHashMap<String, Probe>()
    private val missing = LinkedHashSet<String>()
    private val children = HashMap<String, LinkedHashMap<String, SyncChild>>()
    private val after = HashMap<String, Probe>()
    private var sectionsSeen = 0
    private var finished = false

    fun accept(record: RootBinaryRecord) {
        check(!finished) { "privileged record after the batch listing finished" }
        val path = displayOf(record.rawPath)
        if (path == PRIVILEGED_SECTION_PATH) {
            check(record.size == 0L && record.mtimeMs == 0L &&
                sectionsSeen < PRIVILEGED_SECTION_TYPES.size &&
                record.type == PRIVILEGED_SECTION_TYPES[sectionsSeen]) {
                "unexpected privileged section marker: ${record.type}"
            }
            sectionsSeen++
            return
        }
        check(sectionsSeen > 0) { "privileged record before the first section marker: $path" }
        when (sectionsSeen) {
            1 -> {
                check(path in requested && path !in before && path !in missing) {
                    "unexpected requested directory: $path"
                }
                if (isDirectory(record)) {
                    before[path] = probe(record)
                    children[path] = LinkedHashMap()
                } else {
                    missing.add(path)
                }
            }
            2 -> {
                val listed = children[dirtyParent(path)]
                    ?: error("privileged child of a directory that is not listed: $path")
                val isDir = record.type == "directory"
                // 列举过程中消失的、或者已经换成符号链接之类不再索引的条目：这一轮不列。
                if (!isDir && !record.type.startsWith("regular")) return
                val name = path.substringAfterLast('/')
                check(listed.put(name, SyncChild(name, isDir, record.size, record.mtimeMs)) == null) {
                    "duplicate privileged child: $path"
                }
            }
            else -> {
                val first = before[path]
                    ?: error("privileged after probe of a directory that is not listed: $path")
                check(path !in after) { "duplicate privileged after probe: $path" }
                val next = probe(record)
                // 前后探针不一样（包括列举之后已经不在）的目录不进 after，finish() 把它算作 unstable。
                if (isDirectory(record) && next.stamp == first.stamp) after[path] = next
            }
        }
    }

    fun finish(): PrivilegedListings {
        check(!finished)
        finished = true
        check(sectionsSeen == PRIVILEGED_SECTION_TYPES.size) { "incomplete privileged batch listing" }
        // printf 之后、stat 之前就没了的请求目录，二进制协议层记成 gone 不往上传：
        // before 段没有它的探针记录，就等于它已经不在。
        for (path in requested) {
            if (path !in before) missing.add(path)
        }
        val stable = ArrayList<SyncListing>(before.size)
        val unstable = ArrayList<String>()
        for ((path, first) in before) {
            if (path in after) {
                stable.add(SyncListing(path, first.mtimeMs, children[path]?.values?.toList() ?: emptyList()))
            } else {
                unstable.add(path)
            }
        }
        return PrivilegedListings(stable, missing.toList(), unstable)
    }

    private fun isDirectory(record: RootBinaryRecord) = record.type.startsWith("directory.")

    private fun probe(record: RootBinaryRecord) = Probe(record.type + '|' + record.size, record.mtimeMs)
}
