package com.viewfile.viewfile.core

import java.util.Base64
import java.util.Locale

class IndexScope private constructor(
    val sharedRoots: List<String>,
    val excludedDirectories: List<String>,
    val excludedExtensions: List<String>,
) {
    private val excludedSuffixes = excludedExtensions.map { ".$it" }

    internal fun allowsDirectory(path: String): Boolean =
        excludedDirectories.none { contains(it, path) }

    internal fun allowsFile(name: String): Boolean = excludedSuffixes.isEmpty() ||
        name.lowercase(Locale.ROOT).let { lower -> excludedSuffixes.none { lower.endsWith(it) } }

    internal fun pollsShared(path: String): Boolean =
        allowsDirectory(path) && sharedRoots.any { contains(it, path) }

    internal fun relevantHint(path: String): Boolean = allowsDirectory(path) &&
        (!contains(SHARED, path) || sharedRoots.any { contains(it, path) || contains(path, it) })

    internal fun restrictPrivilegedAreas(areas: List<Area>): List<Area> = areas.flatMap { area ->
        val candidates = if (!contains(SHARED, area.display)) listOf(area) else {
            sharedRoots.mapNotNull { root ->
                when {
                    root == area.display -> area.copy(optionalRoot = true)
                    contains(root, area.display) -> area
                    contains(area.display, root) -> Area(
                        RootScanner.mapDisplay(root, area.display, area.raw), root, area.depth, optionalRoot = true,
                    )
                    else -> null
                }
            }
        }
        candidates.filter { allowsDirectory(it.display) }
    }

    internal fun rawExclusions(area: Area): List<String> =
        excludedDirectories.filter { contains(area.display, it) }
            .map { RootScanner.mapDisplay(it, area.display, area.raw) }

    internal fun toStorage(): String =
        listOf(sharedRoots, excludedDirectories, excludedExtensions).joinToString(";") { group ->
            group.joinToString(".") { Base64.getUrlEncoder().withoutPadding().encodeToString(it.toByteArray()) }
        }

    internal fun fingerprintSuffix(): String = if (
        sharedRoots == DEFAULT.sharedRoots && excludedDirectories.isEmpty() && excludedExtensions.isEmpty()
    ) "" else {
        // Use text metadata without path separators that can be mistaken for the legacy fields.
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest(toStorage().toByteArray(Charsets.UTF_8))
        ",scope=" + digest.joinToString("") { "%02x".format(it) }
    }

    companion object {
        private const val SHARED = RootScanner.FUSE_SDCARD
        val DEFAULT = IndexScope(listOf(SHARED), emptyList(), emptyList())

        @JvmStatic
        fun fromChannel(map: Map<*, *>?): IndexScope {
            fun values(key: String): List<String> {
                val value = map?.get(key) ?: return emptyList()
                require(value is List<*> && value.all { it is String }) { "无效的索引范围字段：$key" }
                return value.filterIsInstance<String>()
            }
            return normalized(values("sharedRoots"), values("excludedDirectories"), values("excludedExtensions"))
        }

        internal fun fromStorage(value: String?): IndexScope {
            val groups = value?.split(';') ?: return DEFAULT
            require(groups.size == 3) { "Invalid active index scope" }
            val values = groups.map { group ->
                if (group.isEmpty()) emptyList() else group.split('.').map {
                    String(Base64.getUrlDecoder().decode(it), Charsets.UTF_8)
                }
            }
            return normalized(values[0], values[1], values[2])
        }

        internal fun contains(root: String, path: String): Boolean =
            path.startsWith(root) && (root == "/" || path.length == root.length || path[root.length] == '/')

        private fun normalized(roots: List<String>, dirs: List<String>, extensions: List<String>): IndexScope {
            fun collapse(paths: List<String>): List<String> {
                val result = ArrayList<String>()
                for (path in paths.distinct().sorted()) {
                    if (result.none { contains(it, path) }) result.add(path)
                }
                return result
            }
            val validRoots = roots.map { value ->
                canonicalPath(value)?.takeIf { contains(SHARED, it) }
                    ?: throw IllegalArgumentException("索引目录必须位于共享存储：$value")
            }
            val validDirs = dirs.map { value ->
                canonicalPath(value)?.takeIf { it != "/" }
                    ?: throw IllegalArgumentException("请输入有效的排除目录绝对路径：$value")
            }
            val validExtensions = extensions.map {
                it.trim().removePrefix("*").trimStart('.').lowercase(Locale.ROOT)
            }.onEach { extension ->
                require(extension.isNotEmpty() && extension.none { char ->
                    char == '/' || char == '\\' || char == '*' || char == '?' || char.isISOControl()
                }) { "无效的排除扩展名：$extension" }
            }.distinct().sorted()
            return IndexScope(collapse(validRoots).ifEmpty { listOf(SHARED) }, collapse(validDirs), validExtensions)
        }

        private fun canonicalPath(value: String): String? {
            if (!value.startsWith('/') || value.indexOf('\u0000') >= 0) return null
            val parts = value.split('/').filter(String::isNotEmpty)
            if (parts.any { it == "." || it == ".." }) return null
            val path = "/" + parts.joinToString("/")
            return when {
                contains("/sdcard", path) -> RootScanner.mapDisplay(path, "/sdcard", SHARED)
                contains(RootScanner.RAW_MEDIA, path) -> RootScanner.toDisplay(path)
                contains("/data/user/0", path) -> RootScanner.mapDisplay(path, "/data/user/0", "/data/data")
                else -> path
            }
        }
    }
}
