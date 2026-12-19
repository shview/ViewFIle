package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** 探针记录里 stat 输出的一行：类型|大小|修改时间（秒）。 */
internal fun privilegedRecord(path: String, meta: String): RootBinaryRecord {
    val type = meta.substringBefore('|')
    val size = meta.substringAfter('|').substringBefore('|').toLong()
    return RootBinaryRecord(path, type, size, meta.substringAfterLast('|').toLong() * 1000)
}

internal fun privilegedSection(index: Int) =
    RootBinaryRecord(PRIVILEGED_SECTION_PATH, PRIVILEGED_SECTION_TYPES[index], 0, 0)

/** 一条稳定的目录探针：类型带纳秒时间，大小字段是 inode。 */
internal const val PROBE_A = "directory.2026-12-05 10:00:00.123456789 +0800|7|1765200000"
internal const val PROBE_B = "directory.2026-12-05 10:00:00.987654321 +0800|7|1765200000"

internal fun listingParser(vararg requested: String) =
    PrivilegedBatchListingParser(requested.toSet()) { it }

class PrivilegedBatchListingTest {
    @Test
    fun commandListsEveryRequestedDirectoryInOneCallWithThreeOrderedSections() {
        val area = Area("/data/media/0/Android", "/storage/emulated/0/Android", 2)
        val rawDirs = listOf("/data/media/0/Android/a b", "/data/media/0/Android/it's", "/data/media/0/Android/中|文")
        val command = privilegedBatchListingCommand(area, rawDirs, IndexScope.DEFAULT)

        assertTrue(command.startsWith(
            "set -- ${rawDirs.joinToString(" ", transform = ::shq)}; set -o pipefail || exit 1; "))
        val before = command.indexOf("viewfile-section-before|0|0")
        val children = command.indexOf("viewfile-section-children|0|0")
        val after = command.indexOf("viewfile-section-after|0|0")
        assertTrue(before > 0 && before < children && children < after)
        // 分节记录的路径不带斜杠，不会和请求的目录重名。
        assertTrue(command.contains("printf 'B1\\n%s\\0viewfile-section-after|0|0\\n' 'viewfile-privileged-section'"))
        // 每段一次 xargs：探针用带纳秒时间和 inode 的格式，子项用普通扫描格式。
        assertEquals(3, Regex("xargs -0 -r -n 256").findAll(command).count())
        assertTrue(command.contains(shq(rootBatchStatScript(ROOT_PROBE_STAT_FORMAT))))
        assertTrue(command.contains(shq(rootBatchStatScript())))
        assertTrue(command.contains("find \"\$@\" -mindepth 1 -maxdepth 1 \\( -type d -o -type f \\) -print0"))
        // 只把此刻仍是目录的请求路径交给 find；已经不在的由 before 段交代。
        assertTrue(command.contains("n=\$#; for d in \"\$@\"; do [ -d \"\$d\" ] && [ ! -L \"\$d\" ] && set -- \"\$@\" \"\$d\"; done; shift \"\$n\"; "))
        // 三段管道都不带参数时整个跳过：`printf '%s\0'` 不带参数会吐出一个孤立的 NUL。
        assertEquals(3, Regex("if \\[ \"\\\$#\" -gt 0 \\]; then ").findAll(command).count())
        // 任一段失败整次调用就以失败退出；解析器靠完整的 after 段判定结果可用。
        assertEquals(3, Regex("\\|\\| exit 1; fi").findAll(command).count())
        assertTrue(command.endsWith("|| exit 1; fi"))
        assertFalse(command.contains("/dev/null"))
    }

    @Test
    fun commandPrunesExcludedDirectoriesRelativeToTheRawArea() {
        val area = Area("/data/media/0/Android", "/storage/emulated/0/Android", 2)
        val scope = IndexScope.fromChannel(mapOf(
            "sharedRoots" to listOf(RootScanner.FUSE_SDCARD),
            "excludedDirectories" to listOf("/storage/emulated/0/Android/obb"),
        ))
        val command = privilegedBatchListingCommand(area, listOf("/data/media/0/Android/pkg"), scope)
        assertTrue(command.contains("\\( -path '/data/media/0/Android/obb' \\) -prune -o "))
    }

    @Test
    fun stableDirectoriesAreListedAndVanishedOnesAreMissing() {
        val dir = "/data/data/dir"
        val nested = "/data/data/dir/\nchild "
        val gone = "/data/data/gone"
        val parser = listingParser(dir, nested, gone)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedRecord(nested, PROBE_B))
        parser.accept(privilegedRecord(gone, "gone|0|0"))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedRecord(nested, "directory|0|1000"))
        parser.accept(privilegedRecord("/data/data/dir/pipe|name ' \" q", "regular file|12|34"))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedRecord(nested, PROBE_B))

        val result = parser.finish()
        assertEquals(listOf(dir, nested), result.listings.map { it.path })
        assertEquals(1_765_200_000_000L, result.listings[0].mtime)
        assertEquals(listOf("\nchild ", "pipe|name ' \" q"), result.listings[0].children.map { it.name })
        assertEquals(listOf(true, false), result.listings[0].children.map { it.dir })
        assertEquals(12L, result.listings[0].children[1].size)
        assertEquals(34_000L, result.listings[0].children[1].mtime)
        assertTrue(result.listings[1].children.isEmpty())
        assertEquals(listOf(gone), result.missing)
        assertTrue(result.unstable.isEmpty())
    }

    @Test
    fun aRequestedDirectoryThatVanishedBeforeTheProbeCountsAsMissing() {
        // 二进制协议层把 gone 记数后不往上传，解析器根本收不到这个目录的探针记录。
        val dir = "/data/data/dir"
        val vanished = "/data/data/vanished"
        val parser = listingParser(dir, vanished)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord(dir, PROBE_A))

        val result = parser.finish()
        assertEquals(listOf(dir), result.listings.map { it.path })
        assertEquals(listOf(vanished), result.missing)
        assertTrue(result.unstable.isEmpty())
    }

    @Test
    fun aPathThatIsNoLongerADirectoryCountsAsMissing() {
        val dir = "/data/data/dir"
        val file = "/data/data/replaced"
        val parser = listingParser(dir, file)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedRecord(file, "regular file|5|1700000000"))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord(dir, PROBE_A))

        val result = parser.finish()
        assertEquals(listOf(file), result.missing)
        assertEquals(listOf(dir), result.listings.map { it.path })
    }

    @Test
    fun aDirectoryThatChangedDuringTheListingIsUnstableAndNothingOfItIsApplied() {
        for (second in listOf(PROBE_B, "gone|0|0", "regular file|5|1700000000")) {
            val dir = "/data/data/dir"
            val other = "/data/data/other"
            val parser = listingParser(dir, other)
            parser.accept(privilegedSection(0))
            parser.accept(privilegedRecord(dir, PROBE_A))
            parser.accept(privilegedRecord(other, PROBE_A))
            parser.accept(privilegedSection(1))
            parser.accept(privilegedRecord("$dir/child", "directory|0|1000"))
            parser.accept(privilegedRecord("$other/child", "regular file|1|1000"))
            parser.accept(privilegedSection(2))
            parser.accept(privilegedRecord(dir, second))
            parser.accept(privilegedRecord(other, PROBE_A))

            val result = parser.finish()
            assertEquals(listOf(other), result.listings.map { it.path })
            assertEquals(listOf(dir), result.unstable)
            assertTrue(result.missing.isEmpty())
        }
    }

    @Test
    fun childrenThatVanishedOrBecameUnindexableAreLeftOutOfThisListing() {
        val dir = "/data/data/dir"
        val parser = listingParser(dir)
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord(dir, PROBE_A))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedRecord("$dir/vanished", "gone|0|0"))
        parser.accept(privilegedRecord("$dir/link", "symbolic link|0|1000"))
        parser.accept(privilegedRecord("$dir/kept", "regular empty file|0|1000"))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord(dir, PROBE_A))

        assertEquals(listOf("kept"), parser.finish().listings.single().children.map { it.name })
    }

    @Test
    fun rawPathsAreMappedToDisplayPathsBeforeMatchingTheRequest() {
        val area = Area("/data/media/0/Android", "/storage/emulated/0/Android", 2)
        val display = "/storage/emulated/0/Android/pkg"
        val parser = PrivilegedBatchListingParser(setOf(display)) {
            RootScanner.mapDisplay(it, area.raw, area.display)
        }
        parser.accept(privilegedSection(0))
        parser.accept(privilegedRecord("/data/media/0/Android/pkg", PROBE_A))
        parser.accept(privilegedSection(1))
        parser.accept(privilegedRecord("/data/media/0/Android/pkg/cache", "directory|0|1000"))
        parser.accept(privilegedSection(2))
        parser.accept(privilegedRecord("/data/media/0/Android/pkg", PROBE_A))

        val listing = parser.finish().listings.single()
        assertEquals(display, listing.path)
        assertEquals("$display/cache", "${listing.path}/${listing.children.single().name}")
    }

    @Test
    fun incompleteOutputCannotApproveAnything() {
        val dir = "/data/data/dir"
        fun parse(vararg sections: Int) = listingParser(dir).apply {
            accept(privilegedSection(0))
            accept(privilegedRecord(dir, PROBE_A))
            for (index in sections) accept(privilegedSection(index))
        }
        // 没有 after 段：命令在列举途中失败（find、stat 读不到）就是这样的输出。
        assertTrue(runCatching { parse().finish() }.exceptionOrNull() is IllegalStateException)
        assertTrue(runCatching { parse(1).finish() }.exceptionOrNull() is IllegalStateException)
        // after 段到齐了却少了这个目录的探针：当作列举期间变过，同样什么都不能应用。
        val silentAfter = parse(1, 2).finish()
        assertTrue(silentAfter.listings.isEmpty())
        assertEquals(listOf(dir), silentAfter.unstable)
    }

    @Test
    fun malformedStreamsFailClosed() {
        val dir = "/data/data/dir"
        val other = "/data/data/other"
        fun rejected(block: (PrivilegedBatchListingParser) -> Unit): Boolean {
            val parser = listingParser(dir)
            return runCatching {
                block(parser)
                parser.finish()
            }.exceptionOrNull() is IllegalStateException
        }
        assertTrue(rejected { it.accept(privilegedRecord(dir, PROBE_A)) }) // 分节记录之前
        assertTrue(rejected { it.accept(privilegedSection(1)) }) // 顺序不对
        assertTrue(rejected { it.accept(privilegedSection(0)); it.accept(privilegedSection(0)) }) // 重复
        assertTrue(rejected { it.accept(privilegedSection(0)); it.accept(privilegedRecord(other, PROBE_A)) }) // 没请求过
        assertTrue(rejected { it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A)); it.accept(privilegedRecord(dir, PROBE_A)) }) // 重复
        assertTrue(rejected {
            it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A))
            it.accept(privilegedSection(1)); it.accept(privilegedRecord("$other/child", "directory|0|1000"))
        }) // 父目录没在列
        assertTrue(rejected {
            it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A))
            it.accept(privilegedSection(1)); it.accept(privilegedRecord("$dir/a", "directory|0|1000"))
            it.accept(privilegedRecord("$dir/a", "regular file|0|1000"))
        }) // 重名
        assertTrue(rejected {
            it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A))
            it.accept(privilegedSection(1)); it.accept(privilegedSection(2))
            it.accept(privilegedRecord(other, PROBE_A))
        }) // after 段多了个目录
        assertTrue(rejected {
            it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A))
            it.accept(privilegedSection(1)); it.accept(privilegedSection(2))
            it.accept(privilegedRecord(dir, PROBE_A)); it.accept(privilegedRecord(dir, PROBE_A))
        }) // after 段重复
        assertTrue(rejected {
            it.accept(privilegedSection(0)); it.accept(privilegedRecord(dir, PROBE_A))
            it.accept(privilegedSection(1)); it.accept(privilegedSection(2)); it.accept(privilegedSection(2))
        }) // 三段之后还有输出
    }
}
