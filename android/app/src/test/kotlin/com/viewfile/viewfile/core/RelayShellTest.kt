package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 桌面中转通道的协议层：请求体形状、应答解析（成功/拒绝/畸形）、以及 tier 顺序。
 *
 * 这一层不碰网络也不碰 Android API，纯粹钉住「手机发出去的是什么、回来看懂的是什么」。
 */
class RelayShellTest {
    @Test
    fun requestBodyCarriesTheShellActionAndEscapedCommand() {
        val body = relayRequestBody("ls -la /data/local/tmp")
        assertTrue(body.contains("\"action\":\"shell\""))
        assertTrue(body.contains("\"command\":\"ls -la /data/local/tmp\""))
        // 命令里带引号与换行时必须转义，否则请求体会被破坏。
        val tricky = relayRequestBody("printf 'a\"b'\n")
        assertTrue(tricky.contains("\\\""))
        assertTrue(tricky.contains("\\n"))
    }

    @Test
    fun successfulReplyYieldsStdoutStderrAndExitCode() {
        val result = parseRelayReply(
            "{\"ok\":true,\"result\":{\"code\":0,\"stdout\":\"a\\nb\\n\",\"stderr\":\"\"}}",
        )
        assertEquals(0, result.code)
        assertEquals("a\nb\n", result.out)
        assertEquals("", result.err)
    }

    @Test
    fun nonZeroExitCodeIsReported() {
        val result = parseRelayReply(
            "{\"ok\":true,\"result\":{\"code\":2,\"stdout\":\"\",\"stderr\":\"denied\"}}",
        )
        assertEquals(2, result.code)
        assertEquals("denied", result.err)
    }

    @Test
    fun rejectionCarriesTheReasonFromTheBridge() {
        val result = parseRelayReply(
            "{\"ok\":false,\"error\":\"命令包含重定向，已拒绝\"}",
        )
        assertEquals(-1, result.code)
        assertEquals("", result.out)
        assertEquals("命令包含重定向，已拒绝", result.err)
    }

    @Test
    fun malformedRepliesAreTreatedAsFailures() {
        assertEquals(-1, parseRelayReply("").code)
        assertEquals(-1, parseRelayReply("not json").code)
        // 半截的应答也不能当成成功。
        assertTrue(parseRelayReply("{\"ok\":true,").err.isNotEmpty())
    }

    @Test
    fun readsEscapedUnicodeAndControlCharacters() {
        assertEquals("tab\there", unescapeJson("tab\\there"))
        assertEquals("中文", unescapeJson("\\u4e2d\\u6587"))
        assertEquals("quote\"slash\\", unescapeJson("quote\\\"slash\\\\"))
    }

    @Test
    fun relaySitsBetweenShizukuAndTheLegacyAdbShellLane() {
        assertEquals(PrivShell.Tier.ROOT, PrivShell.pickTier(true, true, true, true))
        assertEquals(PrivShell.Tier.SHIZUKU, PrivShell.pickTier(false, true, true, true))
        assertEquals(PrivShell.Tier.RELAY, PrivShell.pickTier(false, false, true, true))
        assertEquals(PrivShell.Tier.ADB_SHELL, PrivShell.pickTier(false, false, true, false))
        assertEquals(PrivShell.Tier.NONE, PrivShell.pickTier(false, false, false, false))
    }

    @Test
    fun relayTierKeepsItsNameStableForTheScanConfig() {
        // 扫描配置里存的是 tier 的 name，写进去就要能被读回来。
        val restored = PrivShell.Tier.entries
            .firstOrNull { it.name == PrivShell.Tier.RELAY.name }
        assertNotNull(restored)
        assertEquals(PrivShell.Tier.RELAY, restored)
    }

    @Test
    fun privilegedBatchIsLargeEnoughToAmortiseOneRoundTrip() {
        // 桌面中转一次往返约 87-100 毫秒；一批至少 256 个目录，摊薄后每目录 ~0.4 毫秒。
        assertTrue(SyncScanner.PRIVILEGED_BATCH_SIZE >= 256)
    }
}
