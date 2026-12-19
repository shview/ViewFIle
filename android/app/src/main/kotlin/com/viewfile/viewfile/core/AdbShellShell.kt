package com.viewfile.viewfile.core

import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.util.Log
import java.io.InputStream

/**
 * ADB 授权通道：桌面端用 adb 在手机上拉起一个 **shell（uid 2000）** 身份的守护进程
 * （`libvfwatch.so --serve`），本对象通过抽象 socket 让它执行只读命令。
 *
 * 权限与 Shizuku 的 shell 模式相同：能读 `/data/media/0`、`/data/local/tmp`、
 * `Android/data`，但读不到别的应用的 `/data/data` —— 那一条仍然只有 root 能做。
 * 通道不可用（守护进程没起来、socket 连不上）时，调用方必须原样退回原来的行为。
 */
object AdbShellShell {
    private const val TAG = "ViewFile/AdbShell"
    private const val CONNECT_TIMEOUT_MS = 1500L

    @Volatile private var checked = false
    @Volatile private var available = false

    fun getAvailable(refresh: Boolean = false): Boolean {
        if (refresh) checked = false
        if (checked) return available
        available = try {
            ping()
        } catch (t: Throwable) {
            Log.w(TAG, "ping failed: ${t.message}")
            false
        }
        checked = true
        Log.i(TAG, "adb shell lane available = $available")
        return available
    }

    /** 连上守护进程发一次 PING；能读回 PONG 才算可用。 */
    fun ping(): Boolean {
        val socket = try {
            open( CONNECT_TIMEOUT_MS)
        } catch (_: Throwable) {
            null
        } ?: return false
        return try {
            socket.setSoTimeout(1500)
            val out = socket.outputStream
            out.write(AdbShellProtocol.pingRequest().toByteArray(Charsets.UTF_8))
            out.flush()
            val line = readLine(socket.inputStream) ?: return false
            val frame = AdbShellProtocol.parseFrameHeader(line) ?: return false
            if (frame.kind != AdbFrameKind.PONG || frame.length <= 0) return false
            val body = readExactly(socket.inputStream, frame.length)
            String(body, Charsets.UTF_8) == "PONG"
        } catch (_: Throwable) {
            false
        } finally {
            runCatching { socket.close() }
        }
    }

    fun run(command: String, timeoutMs: Long = 15_000): SuShell.Result {
        val out = StringBuilder()
        val result = runBinary(command, timeoutMs) { chunk, length ->
            out.append(String(chunk, 0, length, Charsets.UTF_8))
        }
        return SuShell.Result(result.code, out.toString(), result.err)
    }

    fun runStream(command: String, timeoutMs: Long = 600_000, onLine: (String) -> Unit): SuShell.Result {
        val pending = StringBuilder()
        fun flushLines(done: Boolean) {
            var index = pending.indexOf("\n")
            while (index >= 0) {
                onLine(pending.substring(0, index))
                pending.delete(0, index + 1)
                index = pending.indexOf("\n")
            }
            if (done && pending.isNotEmpty()) {
                onLine(pending.toString())
                pending.setLength(0)
            }
        }
        val result = runBinary(command, timeoutMs) { chunk, length ->
            pending.append(String(chunk, 0, length, Charsets.UTF_8))
            flushLines(false)
        }
        flushLines(true)
        return result
    }

    fun runBinary(
        command: String,
        timeoutMs: Long = 600_000,
        onChunk: (ByteArray, Int) -> Unit,
    ): SuShell.Result {
        val payload = command.toByteArray(Charsets.UTF_8)
        if (payload.size > AdbShellProtocol.CMD_MAX_BYTES) {
            return SuShell.Result(-1, "", "命令过长（${payload.size} 字节）")
        }
        val socket = try {
            open(CONNECT_TIMEOUT_MS)
        } catch (t: Throwable) {
            return SuShell.Result(-1, "", "连不上 ADB 授权通道：${t.message ?: t}")
        } ?: return SuShell.Result(-1, "", "连不上 ADB 授权通道")
        val err = StringBuilder()
        try {
            socket.setSoTimeout(timeoutMs.coerceIn(1_000L, 600_000L).toInt())
            val out = socket.outputStream
            out.write(AdbShellProtocol.requestHeader(payload.size).toByteArray(Charsets.UTF_8))
            out.write(payload)
            out.flush()
            val input = socket.inputStream
            while (true) {
                val line = readLine(input) ?: break
                AdbShellProtocol.parseErrorReply(line)?.let { reason ->
                    return SuShell.Result(-1, "", "ADB 授权通道拒绝：$reason")
                }
                val frame = AdbShellProtocol.parseFrameHeader(line) ?: continue
                when (frame.kind) {
                    AdbFrameKind.STDOUT -> {
                        val data = readExactly(input, frame.length)
                        onChunk(data, frame.length)
                    }
                    AdbFrameKind.STDERR -> {
                        val data = readExactly(input, frame.length)
                        err.append(String(data, Charsets.UTF_8))
                    }
                    AdbFrameKind.EXIT -> {
                        val code = AdbShellProtocol.parseExitCode(readLine(input) ?: "") ?: -1
                        return SuShell.Result(code, "", err.toString())
                    }
                    else -> readExactly(input, frame.length)
                }
            }
            return SuShell.Result(-1, "", err.toString().ifBlank { "ADB 授权通道提前关闭" })
        } catch (t: Throwable) {
            return SuShell.Result(-1, "", "ADB 授权通道：${t.message ?: t}")
        } finally {
            runCatching { socket.close() }
        }
    }

    private fun open(timeoutMs: Long): LocalSocket? {
        val socket = LocalSocket()
        socket.connect(LocalSocketAddress(AdbShellProtocol.SOCKET_NAME,
            LocalSocketAddress.Namespace.ABSTRACT),
            timeoutMs.coerceIn(200L, 5_000L).toInt())
        return socket
    }

    private fun readLine(input: InputStream): String? {
        val buffer = StringBuilder()
        while (true) {
            val value = input.read()
            if (value < 0) return if (buffer.isEmpty()) null else buffer.toString()
            if (value == '\n'.code) return buffer.toString()
            buffer.append(value.toChar())
            if (buffer.length > 4096) return null
        }
    }

    private fun readExactly(input: InputStream, count: Int): ByteArray {
        val data = ByteArray(count)
        var got = 0
        while (got < count) {
            val read = input.read(data, got, count - got)
            if (read <= 0) break
            got += read
        }
        return if (got == count) data else data.copyOf(got)
    }
}
