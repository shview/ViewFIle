package com.viewfile.viewfile.core

/**
 * ADB 授权通道的线上协议（纯逻辑，只给测试与客户端共用，不碰 Android 类型）。
 *
 * 守护进程是 `libvfwatch.so --serve`，由桌面端用 adb 以 shell（uid 2000）身份拉起，
 * 在**抽象命名空间**建 Unix socket `viewfile.adb.v1`（本机可见、无需文件权限）。
 *
 * 请求：`PING\n`，或 `EXEC <字节数>\n` + 正好那么多字节的 shell 命令（命令里不允许 NUL）。
 * 应答：`<n> S\n< n 字节 stdout>`、`<n> E\n< n 字节 stderr>`，最后 `0 X\n<退出码>\n`；
 *       `PING` 的应答是 `0 P\nPONG`；错误是 `ERR <原因>\n` 后关闭连接。
 *
 * 只读：守护进程只执行 `sh -c` 命令，不提供任何写操作，越权面与 `adb shell` 相同。
 */
internal enum class AdbFrameKind { STDOUT, STDERR, EXIT, PONG, OTHER }

internal data class AdbFrame(val kind: AdbFrameKind, val length: Int)

internal object AdbShellProtocol {
    const val SOCKET_NAME = "viewfile.adb.v1"

    /** 守护进程同时监听的本机回环 TCP 端口（应用侧走这里，避开 SELinux）。 */
    const val TCP_PORT = 39147
    const val CMD_MAX_BYTES = 256 * 1024
    private const val HEADER_MAX = 4096

    fun requestHeader(commandBytes: Int): String = "EXEC $commandBytes\n"

    fun pingRequest(): String = "PING\n"

    /** 解析 `<n> <kind>` 形式的应答帧头；格式不对返回 null（调用方按坏帧处理）。 */
    fun parseFrameHeader(line: String): AdbFrame? {
        if (line.isEmpty() || line.length > HEADER_MAX) return null
        val space = line.indexOf(' ')
        if (space <= 0 || space != line.lastIndexOf(' ')) return null
        val count = line.substring(0, space).toIntOrNull() ?: return null
        if (count < 0 || count > CMD_MAX_BYTES * 4) return null
        val kind = when (line.substring(space + 1)) {
            "S" -> AdbFrameKind.STDOUT
            "E" -> AdbFrameKind.STDERR
            "X" -> AdbFrameKind.EXIT
            "P" -> AdbFrameKind.PONG
            else -> return null
        }
        return AdbFrame(kind, count)
    }

    /** `X` 帧后面那一行的退出码；解析不出来返回 null。 */
    fun parseExitCode(line: String): Int? = line.trim().toIntOrNull()?.takeIf { it in 0..255 }

    /** 病毒式的 `ERR ...` 应答：取出原因文本。 */
    fun parseErrorReply(line: String): String? =
        if (line.startsWith("ERR ")) line.removePrefix("ERR ").trim() else null
}
