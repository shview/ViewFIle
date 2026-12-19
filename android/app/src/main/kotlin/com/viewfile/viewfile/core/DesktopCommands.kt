package com.viewfile.viewfile.core

import java.util.Locale

/**
 * 桌面端在 companion socket 上能发起的命令。
 *
 * 请求里带 `"command"` 字段；不带就是老的「取索引帧」，所以旧版桌面端继续能用。
 */
internal enum class DesktopCommand { FRAME, SETTINGS, REBUILD, SYNC }

/**
 * 解析请求里的命令字。
 *
 * - 请求里**没有** `command` → [DesktopCommand.FRAME]（向后兼容）；
 * - 有但类型不对或名字不认识 → `null`，调用方回 `unknown command`。宁可明确拒绝，
 *   也不要猜一个默认行为（猜错就可能把一次写操作当成取帧）。
 *
 * 这里只吃字符串、不碰 `JSONObject`，为的是能在 JVM 单测里直接钉住判定。
 */
internal fun resolveDesktopCommand(hasCommand: Boolean, raw: String?): DesktopCommand? {
    if (!hasCommand) return DesktopCommand.FRAME
    val name = raw?.trim()?.lowercase(Locale.ROOT) ?: return null
    return when (name) {
        "", "frame" -> DesktopCommand.FRAME
        "settings" -> DesktopCommand.SETTINGS
        "rebuild" -> DesktopCommand.REBUILD
        "sync" -> DesktopCommand.SYNC
        else -> null
    }
}

/** `SETTINGS` 的应答：把只读快照塞进 `settings` 字段。 */
internal fun settingsReply(payload: Map<String, Any?>): String =
    "{\"ok\":true,\"settings\":" + jsonObject(payload) + "}"

/** `REBUILD` 的应答：真的开始了是 started=true，否则带原因。 */
internal fun rebuildReply(started: Boolean, reason: String? = null): String =
    if (started) {
        "{\"ok\":true,\"started\":true}"
    } else {
        "{\"ok\":true,\"started\":false,\"reason\":" +
            quote(reason ?: "手机端正在扫描或重建索引。") + "}"
    }

/** 未知命令 / 参数错误的应答。 */
internal fun errorReply(message: String): String =
    "{\"ok\":false,\"error\":" + quote(message) + "}"

private fun jsonObject(values: Map<String, Any?>): String = buildString {
    append('{')
    var first = true
    for ((key, value) in values) {
        if (!first) append(',')
        first = false
        append(quote(key))
        append(':')
        when (value) {
            null -> append("null")
            is Boolean -> append(if (value) "true" else "false")
            is Number -> append(value)
            else -> append(quote(value.toString()))
        }
    }
    append('}')
}

internal fun quote(value: String): String = buildString {
    append('"')
    for (char in value) {
        when (char) {
            '"' -> append("\\\"")
            '\\' -> append("\\\\")
            '\n' -> append("\\n")
            '\r' -> append("\\r")
            '\t' -> append("\\t")
            else -> if (char.code < 0x20) append("\\u%04x".format(char.code)) else append(char)
        }
    }
    append('"')
}
