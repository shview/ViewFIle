package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 桌面端命令字与应答格式：命令字不认识就明确拒绝（回 `unknown command`），
 * 不猜默认行为；应答里的字段名与桌面端解析保持一致。
 */
class DesktopCommandTest {
    @Test
    fun absentCommandKeepsTheLegacyFrameRequest() {
        assertEquals(DesktopCommand.FRAME, resolveDesktopCommand(hasCommand = false, raw = null))
        assertEquals(DesktopCommand.FRAME, resolveDesktopCommand(hasCommand = false, raw = "settings"))
    }

    @Test
    fun knownCommandsAreCaseInsensitive() {
        assertEquals(DesktopCommand.FRAME, resolveDesktopCommand(true, "frame"))
        assertEquals(DesktopCommand.FRAME, resolveDesktopCommand(true, ""))
        assertEquals(DesktopCommand.FRAME, resolveDesktopCommand(true, "  Frame "))
        assertEquals(DesktopCommand.SETTINGS, resolveDesktopCommand(true, "settings"))
        assertEquals(DesktopCommand.SETTINGS, resolveDesktopCommand(true, " SETTINGS "))
        assertEquals(DesktopCommand.REBUILD, resolveDesktopCommand(true, "rebuild"))
        assertEquals(DesktopCommand.SYNC, resolveDesktopCommand(true, "Sync"))
    }

    @Test
    fun unknownOrMalformedCommandsAreRejected() {
        assertNull(resolveDesktopCommand(true, "delete"))
        assertNull(resolveDesktopCommand(true, "set"))
        // 有 command 字段但取不出字符串（比如给了数字）：同样拒绝，不能当成取帧。
        assertNull(resolveDesktopCommand(hasCommand = true, raw = null))
    }

    @Test
    fun settingsReplyCarriesTypedValuesAndNulls() {
        val reply = settingsReply(
            mapOf(
                "deep" to true,
                "system" to false,
                "compact" to null,
                "root" to true,
                "storage" to null,
                "watch" to "inotify",
                "entries" to 441096,
                "tier" to "ADB_SHELL",
                "staleMs" to 1234L,
            ),
        )
        assertTrue(reply.startsWith("{\"ok\":true,\"settings\":{"))
        assertTrue(reply.contains("\"deep\":true"))
        assertTrue(reply.contains("\"system\":false"))
        assertTrue(reply.contains("\"compact\":null"))
        assertTrue(reply.contains("\"entries\":441096"))
        assertTrue(reply.contains("\"staleMs\":1234"))
        assertTrue(reply.contains("\"watch\":\"inotify\""))
        assertTrue(reply.contains("\"tier\":\"ADB_SHELL\""))
        assertTrue(reply.endsWith("}}"))
    }

    @Test
    fun settingsReplyEscapesQuotesAndControlCharacters() {
        val reply = settingsReply(mapOf("watch" to "a\"b\\c\n"))
        assertTrue(reply.contains("\"watch\":\"a\\\"b\\\\c\\n\""))
    }

    @Test
    fun rebuildReplyReportsBothOutcomes() {
        assertEquals("{\"ok\":true,\"started\":true}", rebuildReply(started = true))
        assertEquals(
            "{\"ok\":true,\"started\":false,\"reason\":\"手机端正在扫描或重建索引。\"}",
            rebuildReply(started = false),
        )
        assertTrue(
            rebuildReply(started = false, reason = "索引范围无效")
                .contains("\"reason\":\"索引范围无效\""),
        )
    }

    @Test
    fun errorReplyIsExplicit() {
        assertEquals("{\"ok\":false,\"error\":\"unknown command\"}", errorReply("unknown command"))
    }
}
