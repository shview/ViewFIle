package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * fanotify 单点监听这条新路径：握手行、覆盖判定、喂给辅助进程的清单、
 * 以及「受影响路径 → 该标脏的目录」的映射。
 */
class WatcherFanotifyTest {

    @Test
    fun readyLineUnderstandsFanModeAndStaysCompatibleWithTheOldForm() {
        assertEquals(
            WatcherProtocol.Ready(5, 4, WatcherProtocol.WatchMode.FANOTIFY),
            WatcherProtocol.parseReady("R 5 4 fan"),
        )
        assertEquals(
            WatcherProtocol.Ready(5, 5, WatcherProtocol.WatchMode.FANOTIFY),
            WatcherProtocol.parseReady("R 5 5 fan"),
        )
        // 旧版辅助进程只发两个数字：缺省按 inotify 解释。
        assertEquals(
            WatcherProtocol.Ready(32_768, 31_583, WatcherProtocol.WatchMode.INOTIFY),
            WatcherProtocol.parseReady("R 32768 31583"),
        )
        assertEquals(
            WatcherProtocol.Ready(5, 5, WatcherProtocol.WatchMode.INOTIFY),
            WatcherProtocol.parseReady("R 5 5 inotify"),
        )
        // 不认识的模式字段、缺字段、多字段一律拒绝（宁可退回 inotify 也不要错误解释事件流）。
        assertNull(WatcherProtocol.parseReady("R 5 4 exotic"))
        assertNull(WatcherProtocol.parseReady("R 5"))
        assertNull(WatcherProtocol.parseReady("R 5 4 fan extra"))
        assertNull(WatcherProtocol.parseReady("D 4 fan"))
        assertNull(WatcherProtocol.parseReady("R -1 4 fan"))
    }

    @Test
    fun fanCoverageAcceptsPartialMarksButNeverZero() {
        // 设备上不存在 /odm 时那一条 mark 会失败，属于正常情况。
        assertTrue(WatcherProtocol.coversExpected(
            5, WatcherProtocol.Ready(5, 4, WatcherProtocol.WatchMode.FANOTIFY)))
        assertTrue(WatcherProtocol.coversExpected(
            5, WatcherProtocol.Ready(5, 5, WatcherProtocol.WatchMode.FANOTIFY)))
        // 一个挂载点都没 mark 上：这条路径在这台机器上没用，必须退回 inotify。
        assertFalse(WatcherProtocol.coversExpected(
            5, WatcherProtocol.Ready(5, 0, WatcherProtocol.WatchMode.FANOTIFY)))
        // 清单条数对不上（辅助进程读到的不是我们喂的那份）也不接受。
        assertFalse(WatcherProtocol.coversExpected(
            5, WatcherProtocol.Ready(4, 4, WatcherProtocol.WatchMode.FANOTIFY)))
        assertFalse(WatcherProtocol.coversExpected(
            0, WatcherProtocol.Ready(0, 0, WatcherProtocol.WatchMode.FANOTIFY)))
    }

    @Test
    fun fanFeedStartsWithTheModeAndEndsWithTheDotMarker() {
        val lines = WatcherProtocol.fanFeedLines()
        assertEquals("MODE fan", lines.first())
        assertEquals(".", lines.last())
        assertEquals(WatcherProtocol.FAN_MARK_ROOTS, lines.subList(1, lines.size - 1))
        // /data 必须在第一位：索引里绝大多数「不在 inotify 清单」的目录都在它下面。
        assertEquals("/data", WatcherProtocol.FAN_MARK_ROOTS.first())
        assertTrue(WatcherProtocol.FAN_MARK_ROOTS.size <= WatcherProtocol.MAX_FAN_MARKS)
        // 不合法的挂载点不会进清单，避免污染行协议。
        assertEquals(
            listOf("MODE fan", "/data", "."),
            WatcherProtocol.fanFeedLines(listOf("/data", "relative/path", "/bad\nname")),
        )
    }

    @Test
    fun fanPathsMapFromThePidOneNamespaceToIndexedDisplayPaths() {
        assertEquals("/storage/emulated/0", fanPathToDisplay("/data/media/0"))
        assertEquals(
            "/storage/emulated/0/Download/x.txt",
            fanPathToDisplay("/data/media/0/Download/x.txt"),
        )
        // 共享存储的显示路径本身就是索引里的写法，原样通过。
        assertEquals("/storage/emulated/0/DCIM/a.jpg", fanPathToDisplay("/storage/emulated/0/DCIM/a.jpg"))
        assertEquals("/data/data/com.example/files", fanPathToDisplay("/data/data/com.example/files"))
        assertEquals("/system/etc/hosts", fanPathToDisplay("/system/etc/hosts"))
        // 不参与索引的挂载点：收到也不该触发同步。
        assertNull(fanPathToDisplay("/apex/com.android.runtime/lib64"))
        assertNull(fanPathToDisplay("/mnt/expand/whatever"))
        assertNull(fanPathToDisplay("relative"))
        assertNull(fanPathToDisplay(""))
    }

    @Test
    fun fanEventsResolveToTheNearestIndexedDirectory() {
        val indexed = setOf(
            "/storage/emulated/0/Download",
            "/data/data",
        )
        val lookup: (String) -> Boolean = { it in indexed }
        val parent: (String) -> String? = { path ->
            if (path == "/") null else path.substringBeforeLast('/').ifEmpty { "/" }
        }

        // 文件命中它的父目录。
        assertEquals(
            "/storage/emulated/0/Download",
            resolveFanDirtyDirectory("/data/media/0/Download/report.pdf", lookup, parent),
        )
        // 刚被删掉的目录（自己已不在索引里）命中最接近的存活祖先。
        assertEquals(
            "/storage/emulated/0/Download",
            resolveFanDirtyDirectory("/storage/emulated/0/Download/VFQA_perf_gone/a.txt", lookup, parent),
        )
        // 索引只到上一级时也能落点。
        assertEquals(
            "/data/data",
            resolveFanDirtyDirectory("/data/data/com.example/files/cache.dat", lookup, parent),
        )
        // 一个祖先都不在索引里：返回 null，交给周期性全量发现，不要放大成整范围同步。
        assertNull(resolveFanDirtyDirectory("/system/etc/hosts", lookup, parent))
        assertNull(resolveFanDirtyDirectory("/apex/com.android.runtime/bin/app_process", lookup, parent))
        // 路径本身不合法时也返回 null。
        assertNull(resolveFanDirtyDirectory("/data/media/0/a\nb", lookup, parent))
    }

    @Test
    fun fanEventLinesRejectBrokenPayloads() {
        assertEquals("/data/data/com.example", WatcherProtocol.parseDirtyPath("F /data/data/com.example"))
        assertEquals(
            "/storage/emulated/0/a b c",
            WatcherProtocol.parseDirtyPath("F /storage/emulated/0/a b c"),
        )
        assertNull(WatcherProtocol.parseDirtyPath("D 3"))
        assertNull(WatcherProtocol.parseDirtyPath("F relative/path"))
        assertNull(WatcherProtocol.parseDirtyPath("F "))
        assertNull(WatcherProtocol.parseDirtyPath("F /data/data/a\nb"))
        assertNull(WatcherProtocol.parseDirtyPath("X"))
    }
}
