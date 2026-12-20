package com.viewfile.viewfile.core

import android.util.Log
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/**
 * 桌面中转通道（relay）：应用把只读命令发给电脑，电脑用 `adb shell` 执行后回传。
 *
 * 为什么需要它：应用（untrusted_app）**连不上**任何 shell 身份进程——抽象 socket 被
 * SELinux 拒（`Permission denied`），连 shell 自己起的回环 TCP 也被拒。但**adbd 建的
 * 反向端口**（`adb reverse`）是允许的（React Native / Metro 就是这么工作的），于是把
 * 特权命令绕到电脑上执行。
 *
 * 权限等于 shell（uid 2000）：能读共享存储视图与 `/data/local/tmp`，读不到别的应用的
 * `/data/data`（那一条仍然只有 root）。端口与令牌由桌面端在 `SETTINGS` 应答里下发，
 * 本对象缓存它们；拿不到就视为不可用，调用方原样退回。
 */
internal object RelayShell {
    private const val TAG = "ViewFile/Relay"
    private const val CONNECT_TIMEOUT_MS = 2_000
    // 一批 256 个目录的列举要几秒到几十秒，读超时必须比它宽。
    private const val READ_TIMEOUT_MS = 120_000
    private const val CMD_MAX_BYTES = 96 * 1024

    @Volatile private var port: Int = 0
    @Volatile private var token: String? = null
    @Volatile private var checkedAtMs = 0L
    @Volatile private var available = false
    private const val RETRY_AFTER_MS = 20_000L

    /** 桌面端下发端口与令牌（`SETTINGS` 请求里带过来的）。端口/令牌变了就作废旧探测。 */
    fun configure(port: Int?, token: String?) {
        val nextPort = port?.takeIf { it in 1..65535 } ?: 0
        val nextToken = token?.takeIf { it.isNotBlank() }
        if (nextPort == this.port && nextToken == this.token) return
        this.port = nextPort
        this.token = nextToken
        available = false
        checkedAtMs = 0L
        Log.i(TAG, "configured port=$nextPort hasToken=${nextToken != null}")
    }

    fun clear() = configure(null, null)

    val configured: Boolean get() = port > 0 && token != null

    fun getAvailable(refresh: Boolean = false): Boolean {
        if (!configured) return false
        val now = android.os.SystemClock.elapsedRealtime()
        if (!refresh && checkedAtMs > 0 && now - checkedAtMs < RETRY_AFTER_MS) return available
        checkedAtMs = now
        available = try {
            run("printf ok").code == 0
        } catch (t: Throwable) {
            Log.w(TAG, "probe failed: ${t.javaClass.simpleName}: ${t.message}")
            false
        }
        Log.i(TAG, "relay lane available = $available (port=$port)")
        return available
    }

    fun run(command: String, timeoutMs: Long = 15_000): SuShell.Result {
        val out = StringBuilder()
        val result = runBinary(command, timeoutMs) { chunk, length ->
            out.append(String(chunk, 0, length, Charsets.UTF_8))
        }
        return SuShell.Result(result.code, out.toString(), result.err)
    }

    fun runStream(
        command: String,
        timeoutMs: Long = 600_000,
        onLine: (String) -> Unit,
    ): SuShell.Result {
        val result = run(command, timeoutMs)
        if (result.out.isNotEmpty()) {
            result.out.split('\n').forEach { if (it.isNotEmpty()) onLine(it) }
        }
        return result
    }

    /**
     * 中转是一次 HTTP 往返：stdout 整块回来，所以这里只回调一次。调用方（`SyncScanner`）
     * 的解析器本来就吃完整字符串，不受影响。
     */
    fun runBinary(
        command: String,
        timeoutMs: Long = 600_000,
        onChunk: (ByteArray, Int) -> Unit,
    ): SuShell.Result {
        if (!configured) return SuShell.Result(-1, "", "桌面中转通道未配置")
        val bytes = command.toByteArray(Charsets.UTF_8)
        if (bytes.size > CMD_MAX_BYTES) {
            return SuShell.Result(-1, "", "命令过长（${bytes.size} 字节）")
        }
        val body = relayRequestBody(command)
        val response = try {
            post(body, timeoutMs)
        } catch (t: Throwable) {
            return SuShell.Result(-1, "", "连不上桌面中转通道：${t.message ?: t}")
        }
        val result = parseRelayReply(response)
        val payload = result.out.toByteArray(Charsets.UTF_8)
        if (payload.isNotEmpty()) onChunk(payload, payload.size)
        return result
    }

    private fun post(body: String, timeoutMs: Long): String {
        val connection = URL("http://127.0.0.1:$port/control").openConnection() as HttpURLConnection
        return try {
            connection.requestMethod = "POST"
            connection.connectTimeout = CONNECT_TIMEOUT_MS
            connection.readTimeout = timeoutMs.coerceIn(1_000L, READ_TIMEOUT_MS.toLong()).toInt()
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            connection.setRequestProperty("Authorization", "Bearer ${token!!}")
            connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            val code = connection.responseCode
            val stream = if (code in 200..299) connection.inputStream else connection.errorStream
            stream?.bufferedReader()?.use { it.readText() } ?: ""
        } finally {
            runCatching { connection.disconnect() }
        }
    }
}

/** 请求体：`{"action":"shell","command":"…"}`；纯函数便于单测。 */
internal fun relayRequestBody(command: String, action: String = "shell"): String =
    "{\"action\":${quote(action)},\"command\":${quote(command)}}"

/**
 * 解析桌面桥的应答：
 * 成功 `{"ok":true,"result":{"code":0,"stdout":"…","stderr":"…"}}`；
 * 失败 `{"ok":false,"error":"…"}`。
 * 任何解析不了的东西都当成失败，绝不把「没读懂」当成「命令成功」。
 */
internal fun parseRelayReply(json: String): SuShell.Result {
    val text = json.trim()
    if (text.isEmpty()) return SuShell.Result(-1, "", "桌面中转通道没有返回内容")
    // 极简解析：只取顶层 ok/error 与 result 里的 code/stdout/stderr，避免引入额外依赖。
    val ok = readBoolean(text, "ok")
        ?: return SuShell.Result(-1, "", "桌面中转通道的应答无法解析")
    if (!ok) {
        return SuShell.Result(-1, "", readString(text, "error") ?: "桌面中转通道拒绝了这条命令")
    }
    // ok=true 却没有 result 说明应答被截断/版本不匹配，不能当成「命令成功、没有输出」。
    if (!text.contains("\"result\"")) {
        return SuShell.Result(-1, "", "桌面中转通道的应答不完整")
    }
    val code = readLong(text, "code") ?: 0L
    return SuShell.Result(
        code.toInt(),
        readString(text, "stdout") ?: "",
        readString(text, "stderr") ?: "",
    )
}

private fun readBoolean(json: String, key: String): Boolean? {
    val match = Regex("\"$key\"\\s*:\\s*(true|false)").find(json) ?: return null
    return match.groupValues[1] == "true"
}

private fun readLong(json: String, key: String): Long? =
    Regex("\"$key\"\\s*:\\s*([-+]?\\d+)").find(json)?.groupValues?.get(1)?.toLongOrNull()

/** 读一个 JSON 字符串字段并反转义（只处理 `\" \\ \n \r \t \uXXXX`）。 */
private fun readString(json: String, key: String): String? {
    val match = Regex("\"$key\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").find(json) ?: return null
    return unescapeJson(match.groupValues[1])
}

internal fun unescapeJson(value: String): String {
    if (!value.contains('\\')) return value
    val out = StringBuilder(value.length)
    var index = 0
    while (index < value.length) {
        val char = value[index]
        if (char != '\\' || index + 1 >= value.length) {
            out.append(char)
            index++
            continue
        }
        when (val next = value[index + 1]) {
            '"' -> out.append('"')
            '\\' -> out.append('\\')
            '/' -> out.append('/')
            'n' -> out.append('\n')
            'r' -> out.append('\r')
            't' -> out.append('\t')
            'b' -> out.append('\b')
            'f' -> out.append('\u000c')
            'u' -> {
                val hex = value.substring(index + 2, minOf(index + 6, value.length))
                val code = hex.toIntOrNull(16)
                if (code != null) out.append(code.toChar())
                index += 6
                continue
            }
            else -> out.append(next)
        }
        index += 2
    }
    return out.toString()
}
