package com.viewfile.viewfile.core

import android.util.Log

/** Areas visible through the selected privileged backend. */
data class Area(
    val raw: String,
    val display: String,
    val depth: Int = 0,
    val optionalRoot: Boolean = false,
)

class RootScanner(private val nativeScanner: String? = null) {
    class Count(var files: Int = 0, var dirs: Int = 0)

    fun scanInto(
        writer: IndexSink,
        areas: List<Area>,
        scope: IndexScope = IndexScope.DEFAULT,
        onProgress: ((area: String, files: Int, dirs: Int) -> Unit)? = null
    ): Count {
        val total = Count()
        for (area in areas) {
            if (!scope.allowsDirectory(area.display)) continue
            if (area.optionalRoot && !checkNotNull(privilegedRootPresent(area)) {
                    "Could not read the selected privileged directory: ${area.display}"
                }) continue
            val raw = area.raw
            val display = area.display
            val areaStart = System.currentTimeMillis()
            var areaFiles = 0
            var areaDirs = 0
            var foundRoot = false
            val parser = RootBinaryRecordParser { record ->
                val rawPath = record.rawPath
                check(rawPath == raw || rawPath.startsWith("$raw/")) {
                    "privileged scan record escaped area $raw"
                }
                val isDir = record.type == "directory"
                check(isDir || record.type.startsWith("regular")) {
                    "unsupported privileged record type: ${record.type}"
                }
                if (rawPath == raw) {
                    check(isDir && !foundRoot) { "invalid privileged scan root: $raw" }
                    foundRoot = true
                }
                val displayPath = mapDisplay(rawPath, raw, display)
                val name = displayPath.substringAfterLast('/')
                if (!scope.allowsDirectory(displayPath) || (!isDir && !scope.allowsFile(name))) {
                    return@RootBinaryRecordParser
                }
                val parent = displayPath.substringBeforeLast('/').ifEmpty { "/" }
                writer.add(displayPath, parent, name, isDir, record.size, record.mtimeMs)
                if (isDir) {
                    total.dirs++
                    areaDirs++
                } else {
                    total.files++
                    areaFiles++
                }
                if ((areaFiles + areaDirs) % 25_000 == 0) {
                    onProgress?.invoke(display, areaFiles, areaDirs)
                }
            }
            val nativeCommand = nativeScanner?.let { helper ->
                buildString {
                    append("${shq(helper)} ${shq(raw)} ${area.depth}")
                    for (dir in scope.rawExclusions(area)) append(" --exclude-dir ").append(shq(dir))
                    for (ext in scope.excludedExtensions) {
                        // The reader handles Unicode case folding. Pass ASCII rules to the helper.
                        if (ext.all { it.code < 128 }) append(" --exclude-ext ").append(shq(ext))
                    }
                }
            }
            var usedNative = nativeCommand != null
            var receivedBytes = false
            var result = if (nativeCommand != null) {
                PrivShell.runBinary(nativeCommand) { bytes, length ->
                    receivedBytes = receivedBytes || length != 0
                    parser.accept(bytes, length)
                }
            } else PrivShell.runBinary(rootScanCommand(area, scope = scope), onChunk = parser::accept)
            // A shell failure to start the helper leaves the candidate untouched.
            if (usedNative && !receivedBytes && (result.code == 126 || result.code == 127)) {
                usedNative = false
                Log.w(TAG, "native scanner unavailable for $display, using shell walker")
                result = PrivShell.runBinary(rootScanCommand(area, scope = scope), onChunk = parser::accept)
            }
            if (!result.ok || result.err.isNotBlank()) {
                val detail = result.err.take(200).ifBlank { "rc=${result.code}" }
                error("root scan $raw failed: $detail")
            }
            parser.finish()
            if (parser.skippedRecords > 0) {
                Log.w(TAG, "root scan $display skipped ${parser.skippedRecords} entries" +
                    " whose names are not valid UTF-8")
            }
            check(foundRoot) { "root scan did not list area $raw" }
            val elapsedMs = System.currentTimeMillis() - areaStart
            Log.i(TAG, "scan[$display] done: $areaFiles files, $areaDirs dirs in ${elapsedMs}ms" +
                " (walker=${if (usedNative) "native" else "shell"})")
        }
        return total
    }

    class Entry(val rawPath: String, val isDir: Boolean, val size: Long, val mtimeMs: Long)

    companion object {
        /** 从右侧解析（文件名可能含 |）：name|type|size|mtime */
        fun parseStatLine(line: String): Entry? {
            if (line.isEmpty()) return null
            val i3 = line.lastIndexOf('|')
            if (i3 < 0) return null
            val i2 = line.lastIndexOf('|', i3 - 1)
            val i1 = line.lastIndexOf('|', i2 - 1)
            if (i1 < 0 || i2 < 0) return null
            val name = line.substring(0, i1)
            val type = line.substring(i1 + 1, i2)
            val isDir = type == "directory"
            val isFile = type.startsWith("regular")
            if (!isDir && !isFile) return null
            val size = line.substring(i2 + 1, i3).toLongOrNull() ?: return null
            val mtime = line.substring(i3 + 1).trim().toLongOrNull() ?: return null
            if (name.isEmpty() || size < 0 ||
                mtime !in Long.MIN_VALUE / 1000..Long.MAX_VALUE / 1000
            ) return null
            return Entry(name, isDir, size, mtime * 1000)
        }

        fun mapDisplay(rawPath: String, rawRoot: String, displayRoot: String): String =
            if (rawPath == rawRoot) displayRoot
            else if (rawPath.startsWith("$rawRoot/")) displayRoot + rawPath.substring(rawRoot.length)
            else rawPath

        /** /data/media/0/... → /storage/emulated/0/...（浏览与文件操作通用） */
        fun toDisplay(rawPath: String): String =
            mapDisplay(rawPath, RAW_MEDIA, FUSE_SDCARD)

        /** /storage/emulated/0/... → /data/media/0/...（root 操作时换真实路径） */
        fun toRaw(displayPath: String): String =
            mapDisplay(displayPath, FUSE_SDCARD, RAW_MEDIA)

        const val FUSE_SDCARD = "/storage/emulated/0"
        const val RAW_MEDIA = "/data/media/0"

        const val TAG = "ViewFile/Scan"
    }
}

/**
 * Frame paths separately from stat metadata so a newline or separator in a name
 * cannot produce an ambiguous or partial record. exec avoids an extra fork per batch.
 */
internal fun rootScanCommand(
    area: Area,
    directoriesOnly: Boolean = false,
    scope: IndexScope = IndexScope.DEFAULT,
): String {
    val depth = if (area.depth > 0) " -maxdepth ${area.depth}" else ""
    val types = if (directoriesOnly) "-type d" else "\\( -type d -o -type f \\)"
    val emit = rootBatchStatScript()
    return "set -o pipefail || exit 1; " +
            "/system/bin/find ${shq(area.raw)}$depth ${rootPruneExpression(scope.rawExclusions(area))}" +
            "$types -print0 | " +
            "/system/bin/xargs -0 -r -n ${RootBinaryRecordParser.MAX_BATCH} " +
            "/system/bin/sh -c ${shq(emit)} viewfile-stat"
}

/** `-path 排除目录 -prune -o` 前缀；没有排除目录时是空串。 */
internal fun rootPruneExpression(exclusions: List<String>): String =
    exclusions.joinToString(" -o ") { path ->
        val literal = buildString {
            for (char in path) {
                if (char in "\\*?[]") append('\\')
                append(char)
            }
        }
        "-path ${shq(literal)}"
    }.let { if (it.isEmpty()) "" else "\\( $it \\) -prune -o " }

/** 扫描记录用的 stat 格式：类型|大小|修改时间（秒）。 */
internal const val ROOT_STAT_FORMAT = "%F|%s|%Y"

/** 目录探针用的格式：类型字段带上纳秒修改时间，大小字段放 inode。 */
internal const val ROOT_PROBE_STAT_FORMAT = "%F.%y|%i|%Y"

/**
 * xargs 对每一批路径执行的脚本：先报数、报路径，再给出每个路径的元数据。
 * 先整批 stat；有条目在 find 和 stat 之间消失时 stat 会失败，这时逐个来。
 * 已经不在的记为 [RootBinaryRecordParser.GONE]，还在却读不到的才让整批失败。
 */
internal fun rootBatchStatScript(statFormat: String = ROOT_STAT_FORMAT): String {
    val stat = "/system/bin/stat -c '$statFormat'"
    return "printf 'B%s\\n' \"\$#\" && printf '%s\\0' \"\$@\" && " +
            "{ out=\$($stat \"\$@\" 2>&1) && printf '%s\\n' \"\$out\"; } || " +
            "for f do out=\$($stat \"\$f\" 2>&1); if [ \$? -eq 0 ]; then printf '%s\\n' \"\$out\"; " +
            "elif [ -e \"\$f\" ] || [ -L \"\$f\" ]; then printf '%s\\n' \"\$out\" >&2; exit 1; " +
            "else printf '${RootBinaryRecordParser.GONE}|0|0\\n'; fi; done"
}

internal fun privilegedRootPresent(area: Area): Boolean? {
    val result = PrivShell.run(privilegedRootPresenceCommand(area), 8_000L)
    if (!result.ok || result.err.isNotBlank()) return null
    return when (result.out.trim()) {
        "present" -> true
        "absent" -> false
        else -> null
    }
}

internal fun privilegedRootPresenceCommand(area: Area): String {
    val shared = if (IndexScope.contains(RootScanner.RAW_MEDIA, area.raw)) {
        RootScanner.RAW_MEDIA
    } else RootScanner.FUSE_SDCARD
    check(IndexScope.contains(shared, area.raw) && shared != area.raw)
    // A readable ancestor is required before treating an unavailable path as deleted.
    return """
        path=${shq(area.raw)}
        if [ -d "${'$'}path" ] && [ ! -L "${'$'}path" ]; then
            printf present
            exit 0
        fi
        while [ "${'$'}path" != ${shq(shared)} ]; do
            path=${'$'}{path%/*}
            if [ -d "${'$'}path" ]; then
                /system/bin/find "${'$'}path" -maxdepth 1 -print >/dev/null || exit 1
                printf absent
                exit 0
            fi
        done
        exit 1
    """.trimIndent()
}

fun logScanDone(area: String, files: Int, dirs: Int, ms: Long) {
    Log.i(RootScanner.TAG, "scan[$area] done: $files files, $dirs dirs in ${ms}ms")
}
