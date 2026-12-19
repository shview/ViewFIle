package com.viewfile.viewfile.core

import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.os.SystemClock
import android.util.Log
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket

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
    @Volatile private var checkedAtMs = 0L
    private const val RETRY_AFTER_MS = 30_000L
    @Volatile private var available = false

    fun getAvailable(refresh: Boolean = false): Boolean {
        if (refresh) checked = false
        // 桌面端可能在应用启动之后才拉起守护进程：不可用时每 30 秒重探一次，
        // 否则一旦首次探测失败就会一直是 NONE，直到应用重启。
        val stale = checked && !available &&
            (SystemClock.elapsedRealtime() - checkedAtMs) > RETRY_AFTER_MS
        if (checked && !stale) return available
        available = try {
            ping()
        } catch (t: Throwable) {
            Log.w(TAG, "ping failed: ${t.message}")
            false
        }
        checked = true
        checkedAtMs = SystemClock.elapsedRealtime()
        Log.i(TAG, "adb shell lane available = $available")
        return available
    }

    /** 连上守护进程发一次 PING；能读回 PONG 才算可用。 */
    fun ping(): Boolean {
        val socket = try {
            open( CONNECT_TIMEOUT_MS)
        } catch (t: Throwable) {
            Log.w(TAG, "connect(${AdbShellProtocol.SOCKET_NAME}) failed: ${t.javaClass.simpleName}: ${t.message}")
            null
        } ?: return false
        return try {
            runCatching { socket.setSoTimeout(1500) }
            val out = socket.output
            out.write(AdbShellProtocol.pingRequest().toByteArray(Charsets.UTF_8))
            out.flush()
            val line = readLine(socket.input) ?: return false
            val frame = AdbShellProtocol.parseFrameHeader(line) ?: return false
            if (frame.kind != AdbFrameKind.PONG || frame.length <= 0) return false
            val body = readExactly(socket.input, frame.length)
            String(body, Charsets.UTF_8) == "PONG"
        } catch (t: Throwable) {
            Log.w(TAG, "ping failed: ${t.javaClass.simpleName}: ${t.message}")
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
            val out = socket.output
            out.write(AdbShellProtocol.requestHeader(payload.size).toByteArray(Charsets.UTF_8))
            out.write(payload)
            out.flush()
            val input = socket.input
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

    /** 两种传输（回环 TCP / 抽象 socket）共用的最小接口。 */
    private interface Channel {
        val input: InputStream
        val output: java.io.OutputStream
        fun setSoTimeout(ms: Int)
        fun close()
    }

    private class TcpChannel(private val socket: Socket) : Channel {
        override val input: InputStream get() = socket.getInputStream()
        override val output: java.io.OutputStream get() = socket.getOutputStream()
        override fun setSoTimeout(ms: Int) { runCatching { socket.soTimeout = ms } }
        override fun close() { runCatching { socket.close() } }
    }

    private class UnixChannel(private val socket: LocalSocket) : Channel {
        override val input: InputStream get() = socket.inputStream
        override val output: java.io.OutputStream get() = socket.outputStream
        override fun setSoTimeout(ms: Int) { runCatching { socket.setSoTimeout(ms) } }
        override fun close() { runCatching { socket.close() } }
    }

    private fun open(timeoutMs: Long): Channel? {
        // 先走本机回环 TCP：应用连 shell 身份进程创建的抽象 socket 会被 SELinux 拒掉
        // （Pixel/Android 17 上是 connect: Permission denied），回环 TCP 则允许。
        try {
            val socket = Socket()
            socket.connect(InetSocketAddress(InetAddress.getLoopbackAddress(),
                AdbShellProtocol.TCP_PORT), timeoutMs.coerceIn(200L, 5_000L).toInt())
            return TcpChannel(socket)
        } catch (t: Throwable) {
            Log.i(TAG, "tcp ${AdbShellProtocol.TCP_PORT} unavailable: ${t.javaClass.simpleName}")
        }
        // 兜底：抽象 socket（部分 ROM 可能允许）。注意带超时的 connect 在部分版本上抛
        // UnsupportedOperationException，所以用无超时的 connect。
        val unix = LocalSocket()
        unix.connect(LocalSocketAddress(AdbShellProtocol.SOCKET_NAME,
            LocalSocketAddress.Namespace.ABSTRACT))
        return UnixChannel(unix)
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
