package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** ADB 授权通道的线上协议：帧头、退出码、错误应答、请求头。 */
class AdbShellProtocolTest {
    @Test
    fun requestHeaderCarriesTheCommandLength() {
        assertEquals("EXEC 0\n", AdbShellProtocol.requestHeader(0))
        assertEquals("EXEC 128\n", AdbShellProtocol.requestHeader(128))
        assertEquals("PING\n", AdbShellProtocol.pingRequest())
    }

    @Test
    fun parsesTheFramesTheDaemonWrites() {
        assertEquals(
            AdbFrame(AdbFrameKind.STDOUT, 7),
            AdbShellProtocol.parseFrameHeader("7 S"),
        )
        assertEquals(
            AdbFrame(AdbFrameKind.STDERR, 0),
            AdbShellProtocol.parseFrameHeader("0 E"),
        )
        assertEquals(
            AdbFrame(AdbFrameKind.EXIT, 0),
            AdbShellProtocol.parseFrameHeader("0 X"),
        )
        assertEquals(
            AdbFrame(AdbFrameKind.PONG, 4),
            AdbShellProtocol.parseFrameHeader("4 P"),
        )
    }

    @Test
    fun rejectsMalformedFrameHeaders() {
        assertNull(AdbShellProtocol.parseFrameHeader(""))
        assertNull(AdbShellProtocol.parseFrameHeader("7"))
        assertNull(AdbShellProtocol.parseFrameHeader("S 7"))
        assertNull(AdbShellProtocol.parseFrameHeader("7 S 9"))
        assertNull(AdbShellProtocol.parseFrameHeader("-1 S"))
        assertNull(AdbShellProtocol.parseFrameHeader("7 Z"))
        assertNull(AdbShellProtocol.parseFrameHeader("nope S"))
    }

    @Test
    fun parsesTheExitCodeLine() {
        assertEquals(0, AdbShellProtocol.parseExitCode("0"))
        assertEquals(1, AdbShellProtocol.parseExitCode("1\n"))
        assertEquals(127, AdbShellProtocol.parseExitCode(" 127 "))
        assertNull(AdbShellProtocol.parseExitCode(""))
        assertNull(AdbShellProtocol.parseExitCode("256"))
        assertNull(AdbShellProtocol.parseExitCode("-1"))
    }

    @Test
    fun extractsDaemonErrorReasons() {
        assertEquals("bad length", AdbShellProtocol.parseErrorReply("ERR bad length"))
        assertEquals("bad request", AdbShellProtocol.parseErrorReply("ERR  bad request"))
        assertNull(AdbShellProtocol.parseErrorReply("0 X"))
        assertTrue(AdbShellProtocol.parseErrorReply("ERR ")!!.isEmpty())
    }
}
