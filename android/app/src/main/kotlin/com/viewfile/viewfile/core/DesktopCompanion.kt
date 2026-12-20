package com.viewfile.viewfile.core

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.SystemClock
import android.util.Log
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** ADB-only socket. An activity intent can stage a token; a shell or root peer must claim it. */
internal object DesktopCompanion {
    const val TOKEN_EXTRA = "viewfile_desktop_token"
    private const val SOCKET_NAME = "viewfile.desktop.v1"
    private const val TAG = "ViewFile/Desktop"
    private const val REQUEST_BYTES = 1024
    private const val PENDING_MS = 90_000L
    private const val IDLE_MS = 30_000L
    private const val RESPONSE_MS = 120_000L
    private const val MAX_PENDING = 8
    private val tokenPattern = PAIR_TOKEN_PATTERN
    private val pending = LinkedHashMap<String, Long>()
    private var activeToken: String? = null
    private var server: LocalServerSocket? = null
    private var expiry: ScheduledFuture<*>? = null
    private var lease = 0L
    private val timers = ScheduledThreadPoolExecutor(1) { task ->
        daemon(task, "vf-desktop-timeout")
    }.apply { removeOnCancelPolicy = true }
    private val worker = ThreadPoolExecutor(0, 1, 20, TimeUnit.SECONDS,
        SynchronousQueue(), { task -> daemon(task, "vf-desktop-client") })

    /** 当前生效中的配对令牌（未配对时为 null）。 */
    @Synchronized
    fun pairedToken(): String? = activeToken

    /** 现在是否真有桌面端连着：有活跃会话时不再接受 intent 带来的新令牌（防挤下线）。 */
    fun isSessionActive(): Boolean = activeToken != null

    @Synchronized
    fun arm(token: String) {
        if (!tokenPattern.matches(token)) return
        val now = SystemClock.elapsedRealtime()
        pending.entries.removeIf { now >= it.value }
        pending.remove(token)
        pending[token] = now + PENDING_MS
        while (pending.size > MAX_PENDING) pending.remove(pending.keys.first())
        if (server != null) return
        val listener = try {
            LocalServerSocket(SOCKET_NAME)
        } catch (e: java.io.IOException) {
            Log.w(TAG, "Could not bind desktop socket", e)
            return
        }
        server = listener
        daemon({ accept(listener) }, "vf-desktop-listen").start()
    }

    private fun accept(listener: LocalServerSocket) {
        try {
            while (true) {
                val socket = listener.accept()
                val uid = runCatching { socket.peerCredentials.uid }.getOrNull()
                if (uid != 0 && uid != 2000) {
                    close(socket)
                    continue
                }
                try {
                    worker.execute { respond(socket) }
                } catch (_: RejectedExecutionException) {
                    close(socket)
                }
            }
        } catch (e: java.io.IOException) {
            Log.w(TAG, "Desktop socket stopped", e)
        } finally {
            synchronized(this) {
                if (server === listener) server = null
            }
            runCatching { listener.close() }
        }
    }

    private fun respond(socket: LocalSocket) {
        var authenticated = false
        val deadline = timers.schedule({ close(socket) }, RESPONSE_MS, TimeUnit.MILLISECONDS)
        try {
            socket.soTimeout = 3_000
            val request = readRequest(socket.inputStream) ?: return
            val token = request.opt("token") as? String ?: return
            if (!claim(token)) return
            authenticated = true
            val rawCommand = request.opt("command")
            when (resolveDesktopCommand(request.has("command"), rawCommand as? String)) {
                DesktopCommand.FRAME -> {
                    val epoch = request.opt("epoch") as? String
                    val revision = when (val value = request.opt("revision")) {
                        is Long -> value
                        is Int -> value.toLong()
                        else -> null
                    }
                    val waitMs = (request.opt("waitMs") as? Number)?.toLong() ?: 0L
                    Engine.withDesktopIndexFrame(epoch, revision, waitMs) { frame ->
                        DesktopIndexWire.write(socket.outputStream, frame)
                    }
                }
                DesktopCommand.SETTINGS -> {
                    // 桌面端在请求里带上中转端口与令牌：手机缓存它们并在应答里回显。
                    val relayPort = (request.opt("relayPort") as? Number)?.toInt()
                    val relayToken = (request.opt("relayToken") as? String)?.takeIf { it.isNotBlank() }
                    val relay = if (relayPort != null && relayToken != null) {
                        mapOf("port" to relayPort, "token" to relayToken)
                    } else null
                    control(socket, settingsReply(Engine.desktopSettingsPayload(relay)))
                }
                DesktopCommand.REBUILD -> {
                    // 重建是异步启动：这里只回「有没有真的开始」，完成与否由下一次取帧/诊断看到。
                    val started = Engine.startRebuildForDesktop()
                    control(socket, rebuildReply(started,
                        if (started) null else "手机端正在扫描或重建索引，请稍后再试。"))
                }
                DesktopCommand.SYNC -> {
                    // 增量对账要跑几秒，worker 只有一条线程，不能在这儿等；回「已开始」。
                    Engine.syncForDesktop { }
                    control(socket, "{\"ok\":true,\"started\":true}")
                }
                null -> control(socket, errorReply("unknown command"))
            }
        } catch (_: java.io.IOException) {
            // A client can close a connection while the response is in flight.
        } catch (e: RuntimeException) {
            Log.w(TAG, "Desktop response failed", e)
        } finally {
            close(socket)
            deadline.cancel(false)
            if (authenticated) release()
        }
    }

    /** 控制类命令的应答：一行 JSON，不走索引帧那套 gzip 流。 */
    private fun control(socket: LocalSocket, body: String) {
        socket.outputStream.write((body + "\n").toByteArray(Charsets.UTF_8))
        socket.outputStream.flush()
    }
    private fun readRequest(input: InputStream): JSONObject? {
        val buffer = ByteArrayOutputStream(256)
        val source = input.buffered()
        while (buffer.size() < REQUEST_BYTES) {
            val byte = source.read()
            if (byte == -1) return null
            if (byte == '\n'.code) {
                return runCatching { JSONObject(buffer.toString(Charsets.UTF_8.name())) }.getOrNull()
            }
            buffer.write(byte)
        }
        return null
    }

    @Synchronized
    private fun claim(token: String): Boolean {
        if (!tokenPattern.matches(token)) return false
        val now = SystemClock.elapsedRealtime()
        pending.entries.removeIf { now >= it.value }
        val current = activeToken
        if (current == null || !secretEquals(current, token)) {
            val staged = pending.keys.firstOrNull { secretEquals(it, token) } ?: return false
            pending.remove(staged)
            activeToken = staged
        }
        expiry?.cancel(false)
        lease++
        if (current == null) Engine.setDesktopCompanionActive(true)
        return true
    }

    @Synchronized
    private fun release() {
        val finished = lease
        expiry = timers.schedule({
            synchronized(this) {
                if (lease == finished) {
                    expiry = null
                    activeToken = null
                    Engine.setDesktopCompanionActive(false)
                }
            }
        }, IDLE_MS, TimeUnit.MILLISECONDS)
    }

    private fun secretEquals(a: String, b: String): Boolean =
        MessageDigest.isEqual(a.toByteArray(Charsets.US_ASCII), b.toByteArray(Charsets.US_ASCII))

    private fun close(socket: LocalSocket) {
        runCatching { socket.close() }
    }

    private fun daemon(task: Runnable, name: String) = Thread(task, name).apply { isDaemon = true }
}
