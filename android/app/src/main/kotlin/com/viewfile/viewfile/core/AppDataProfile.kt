package com.viewfile.viewfile.core

/**
 * 「应用数据画像」用的纯逻辑：把索引里的目录路径还原成「包名 → 三类根」，
 * 以及子目录分类、排序规则。所有函数都只吃内存里的数据、不碰文件系统，
 * 这样就能在 JVM 单测里钉住边界（包名里的 `.` `-` 数字、obb、非包名目录）。
 */

/** 一个应用的三个可能的数据根。 */
internal enum class AppRootKind(val label: String) {
    PRIVATE("/data/data"),
    EXTERNAL("/storage/emulated/0/Android/data"),
    OBB("/storage/emulated/0/Android/obb"),
}

/** 单独拆出来的子目录（都在私有根之下）。 */
internal val APP_SUBDIR_NAMES = listOf(
    "cache", "files", "databases", "shared_prefs", "code_cache", "no_backup",
)

/** 包名：字母数字、下划线、点、连字符；至少两个字符。 */
internal val APP_PACKAGE_NAME = Regex("[A-Za-z0-9_.-]{2,}")

/**
 * 一个目录路径是不是某个应用根的**直接**子目录：是就返回 (包名, 根类型)。
 * 更深层的路径（`/data/data/<pkg>/files`）返回 null，因为画像只需要根这一级。
 */
internal fun appRootOf(path: String): Pair<String, AppRootKind>? {
    for (kind in AppRootKind.entries) {
        val root = kind.label
        if (!path.startsWith("$root/")) continue
        val name = path.substring(root.length + 1)
        // 必须正好一层；再深就是子目录，不归这里管。
        if (name.isEmpty() || name.contains('/')) continue
        // `.trashed`、`.` 这类不是包名，跳过。
        if (name.startsWith('.')) continue
        if (!APP_PACKAGE_NAME.matches(name)) continue
        return name to kind
    }
    return null
}

/** 从索引里的目录集合认出「有哪些包、各是哪几类根」。顺序按索引里的出现顺序。 */
internal fun appRootsOf(directoryPaths: Iterable<String>): Map<String, Map<AppRootKind, String>> {
    val out = LinkedHashMap<String, MutableMap<AppRootKind, String>>()
    for (path in directoryPaths) {
        val (pkg, kind) = appRootOf(path) ?: continue
        out.getOrPut(pkg) { LinkedHashMap() }[kind] = path
    }
    return out
}

/** 某根下的子目录路径；统计要靠调用方从索引里查，查不到就标未知。 */
internal fun appSubdirPath(root: String, name: String): String =
    if (root.endsWith("/")) root + name else "$root/$name"

/**
 * 列表排序：合计大小倒序；大小未知（null）排在已知之后；同样再按包名升序。
 * 只用来定序，不改任何展示字段。
 */
internal fun appProfileOrder(
    pkg: String,
    totalSize: Long?,
    otherPkg: String,
    otherTotalSize: Long?,
): Int {
    val a = totalSize
    val b = otherTotalSize
    when {
        a != null && b == null -> return -1
        a == null && b != null -> return 1
        a != null && b != null && a != b -> return if (a > b) -1 else 1
    }
    return pkg.compareTo(otherPkg)
}
