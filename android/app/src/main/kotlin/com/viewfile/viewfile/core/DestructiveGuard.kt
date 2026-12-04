package com.viewfile.viewfile.core

/**
 * 删除、重命名、移动只作用于共享存储里面的条目。
 *
 * root 视图下索引能看到 /data、/system 这类系统目录。这样的路径一旦进入破坏性操作，
 * 特权后端会原样执行 rm -rf，所以在 FileOps 的入口统一拦下，三个入口共用同一条规则。
 */
object DestructiveGuard {
    /** (前缀, 前缀之后至少还要有的层数)：内部存储、常见别名、存储卡和内部存储的原始位置。 */
    private val sharedPrefixes = listOf(
        "/storage/emulated" to 2, // /storage/emulated/<用户>/<条目…>
        "/storage" to 2, // /storage/<卷标>/<条目…>
        "/sdcard" to 1,
        "/mnt/sdcard" to 1,
        "/data/media" to 2, // root 视图下 /storage/emulated/<用户> 的原始路径
    )

    const val OUTSIDE_SHARED_STORAGE = "只能修改共享存储（内部存储和存储卡）里的条目"

    /**
     * 折叠多余的分隔符和 . / .. 段。不是以 / 开头、越过根目录或含 NUL 的输入返回 null，
     * 调用方按拒绝处理。
     */
    fun normalize(raw: String): String? {
        if (raw.isEmpty() || raw[0] != '/' || raw.indexOf('\u0000') >= 0) return null
        val parts = ArrayList<String>()
        for (part in raw.split('/')) {
            when (part) {
                "", "." -> Unit
                ".." -> if (parts.isEmpty()) return null else parts.removeAt(parts.size - 1)
                else -> parts.add(part)
            }
        }
        return "/" + parts.joinToString("/")
    }

    /** 位于共享存储内部，且不是存储根目录本身。 */
    fun insideSharedStorage(path: String): Boolean {
        val normalized = normalize(path) ?: return false
        for ((prefix, depth) in sharedPrefixes) {
            if (!normalized.startsWith("$prefix/")) continue
            val rest = normalized.substring(prefix.length + 1)
            // /storage/emulated/<用户> 归上一条规则，不能被当成 "卷标/条目"。
            if (prefix == "/storage" && rest.substringBefore('/') == "emulated") continue
            if (rest.split('/').size >= depth) return true
        }
        return false
    }

    /** 返回 null 表示允许，否则为给用户看的原因。任何一个路径被拒就整体拒绝。 */
    fun reject(vararg paths: String): String? =
        if (paths.all(::insideSharedStorage)) null else OUTSIDE_SHARED_STORAGE

    /**
     * shell 侧的放行规则：按顺序匹配解析后的真实路径，首条命中为准。
     * `*` 的个数就是 [sharedPrefixes] 里的层数。第二条专门接住存储根目录本身，
     * 否则 /storage/emulated/<用户> 会落进后面通用的 /storage 规则。
     */
    private val shellRules = listOf(
        "/storage/emulated/*/*" to true, // /storage/emulated/<用户>/<条目…>
        "/storage/emulated/*" to false,
        "/storage/*/*" to true, // /storage/<卷标>/<条目…>
        "/sdcard/*" to true,
        "/mnt/sdcard/*" to true,
        "/data/media/*/*" to true, // /data/media/<用户>/<条目…>
    )

    /**
     * 特权删除前的 shell 侧复核：先解析真实路径，再决定是否 rm。
     * 目录若是符号链接，rm 会跟着它进入别处；这里保证最终落点仍在共享存储内。
     * 任何解析失败都以 23 退出，调用方视为删除失败。
     */
    fun guardedRemoveScript(quotedPath: String): String {
        val rules = shellRules.joinToString(" ") { (glob, allowed) ->
            "$glob) ${if (allowed) "vf_ok=1 " else ""};;"
        }
        return "vf_real=\$(readlink -f -- $quotedPath) || exit 23; vf_ok=; " +
            "case \"\$vf_real\" in $rules esac; [ -n \"\$vf_ok\" ] || exit 23; rm -rf -- $quotedPath"
    }
}
