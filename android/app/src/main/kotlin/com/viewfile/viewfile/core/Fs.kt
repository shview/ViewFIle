package com.viewfile.viewfile.core

import java.io.File

/**
 * 目录浏览：FUSE/普通路径优先（免 root 可用），root 专属路径与
 * Android/data、Android/obb 封锁区回退到 root stat 管道。
 */
object Fs {

    fun listDir(path: String): Map<String, Any?> {
        val tier = PrivShell.tier()
        if (isFuseBlocked(path)) {
            return if (tier != PrivShell.Tier.NONE) rootListing(path, tier)
            else err("该目录受系统保护（Android 11+ 限制），需要 root 或 Shizuku 才能查看")
        }
        // 仅真 root 可读的区域（如 /data/data）：应用视角可能拿到“部分列表”
        // （只能看到自己与个别系统应用），必须直接走特权列表
        if (PrivShell.needsRealRoot(path)) {
            return when (tier) {
                PrivShell.Tier.ROOT -> rootListing(path, tier)
                PrivShell.Tier.SHIZUKU ->
                    err("该目录只有真正的 root 才能读取（Shizuku 的 shell 身份不够）")
                PrivShell.Tier.RELAY ->
                    err("该目录只有真正的 root 才能读取（桌面中转的 shell 身份不够）")
                PrivShell.Tier.ADB_SHELL ->
                    err("该目录只有真正的 root 才能读取（ADB 授权通道的 shell 身份不够）")
                PrivShell.Tier.NONE ->
                    err(if (File(path).exists()) "无权限读取该目录（需要 root）" else "目录不存在")
            }
        }
        val f = File(path)
        if (!f.isDirectory) return err(if (f.exists()) "不是文件夹" else "目录不存在")
        if (f.canRead()) {
            val kids = f.listFiles()
            if (kids != null) return ok(kids.map { fileEntryMap(it) })
        }
        return if (tier != PrivShell.Tier.NONE) rootListing(path, tier) else err("无权限读取该目录")
    }

    /** FUSE 会隐藏内容的区域：Android 本身（data 子目录被藏）与 Android/{data,obb} */
    private fun isFuseBlocked(p: String): Boolean {
        return Regex("^/storage/emulated/\\d+/Android(/(data|obb))?(/|$)").containsMatchIn(p)
    }

    private fun rootListing(displayPath: String, tier: PrivShell.Tier): Map<String, Any?> {
        val raw = if (tier == PrivShell.Tier.ROOT) RootScanner.toRaw(displayPath) else displayPath
        val find = "find ${shq(raw)} -mindepth 1 -maxdepth 1 -print0"
        // -r：空目录时 xargs 不执行 stat（否则报 rc=123）
        var res = PrivShell.run("$find | xargs -0 -r stat -c '%n|%F|%s|%Y' 2>/dev/null")
        if (!res.ok) {
            // 整批失败多半是有条目在 find 和 stat 之间消失了。逐个确认：已经不在的直接略过，
            // 还在却读不到的才算读取失败。
            res = PrivShell.run("$find | xargs -0 -r -n 200 sh -c ${shq(privilegedListingStatScript())} viewfile-stat")
        }
        if (!res.ok) return err("读取失败: ${res.err.take(120).ifBlank { "rc=${res.code}" }}")
        android.util.Log.i("ViewFile/Fs",
            "rootListing $displayPath tier=${PrivShell.tier()} lines=${res.out.lineSequence().count()} head=${res.out.take(160)}")
        val entries: List<Map<String, Any?>> = res.out.lineSequence()
            .mapNotNull(RootScanner::parseStatLine)
            .map { e ->
                val dp = RootScanner.toDisplay(e.rawPath)
                buildMap<String, Any?> {
                    put("path", dp)
                    put("name", dp.substringAfterLast('/'))
                    put("isDir", e.isDir)
                    put("size", e.size)
                    put("mtime", e.mtimeMs)
                    if (e.isDir) Engine.index.statsFor(dp)?.let {
                        put("dirCount", it.direct)
                        put("dirSize", it.recSize)
                    }
                }
            }
            .sortedWith(dirsFirst)
            .toList()
        return ok(entries)
    }

    private fun fileEntryMap(f: File): Map<String, Any?> = buildMap {
        put("path", f.absolutePath)
        put("name", f.name)
        put("isDir", f.isDirectory)
        put("size", if (f.isDirectory) 0L else f.length())
        put("mtime", f.lastModified())
        if (f.isDirectory) Engine.index.statsFor(f.absolutePath)?.let {
            put("dirCount", it.direct)
            put("dirSize", it.recSize)
        }
    }

    private val dirsFirst = compareByDescending<Map<String, Any?>> { it["isDir"] as Boolean }
        .thenBy { (it["name"] as String).lowercase() }

    /** 文本预览原始字节（Base64）：编码检测与切换由 Dart 侧统一处理。
     *  应用直读优先；读不到走特权通道（root head|base64）。 */
    fun readText(path: String, maxBytes: Int = 4 shl 20): Map<String, Any?> {
        val f = File(path)
        if (f.isFile && f.canRead()) {
            f.inputStream().use { ins ->
                val buf = ByteArray(maxBytes)
                var n = 0
                while (n < buf.size) {
                    val r = ins.read(buf, n, buf.size - n)
                    if (r < 0) break
                    n += r
                }
                return mapOf(
                    "ok" to true,
                    "b64" to android.util.Base64.encodeToString(
                        buf, 0, n, android.util.Base64.NO_WRAP),
                    "truncated" to (f.length() > n),
                )
            }
        }
        val tier = PrivShell.tier()
        if (tier == PrivShell.Tier.NONE) {
            return err(if (f.exists()) "无权限读取该文件" else "文件不存在")
        }
        val raw = if (tier == PrivShell.Tier.ROOT) RootScanner.toRaw(path) else path
        if (PrivShell.needsRealRoot(raw) && tier != PrivShell.Tier.ROOT) {
            return err("该位置只有真正的 root 才能读取")
        }
        // pipefail：head 读不到文件时 base64 仍会成功返回空内容，不能当成成功。
        val res = PrivShell.run("set -o pipefail; head -c $maxBytes ${shq(raw)} 2>/dev/null | base64")
        if (!res.ok) return err("读取失败: rc=${res.code}")
        val b64 = res.out.filterNot { it == '\n' || it == '\r' }
        return mapOf(
            "ok" to true,
            "b64" to b64,
            "truncated" to (f.length() > maxBytes),
        )
    }

    private fun ok(entries: List<Map<String, Any?>>) =
        mapOf("ok" to true, "entries" to entries)

    private fun err(msg: String) = mapOf("ok" to false, "error" to msg)
}

/** 目录列举整批 stat 失败后，逐个确认用的脚本（xargs 传入一批路径）。 */
internal fun privilegedListingStatScript(): String =
    "for f do out=\$(stat -c '%n|%F|%s|%Y' \"\$f\" 2>&1); " +
        "[ \$? -eq 0 ] || { [ -e \"\$f\" ] || [ -L \"\$f\" ] || continue; " +
        "printf '%s\\n' \"\$out\" >&2; exit 9; }; printf '%s\\n' \"\$out\"; done"
