package com.viewfile.viewfile.core

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.BasicFileAttributes
import java.util.ArrayDeque

internal object TransferFiles {
    enum class CopyResult { SUCCESS, FAILED, PARTIAL }

    fun overlapsSource(source: File, target: File): Boolean {
        val sourcePath = displayPath(source.absoluteFile)
        val targetPath = displayPath(target.absoluteFile)
        if (targetPath.startsWith(sourcePath)) return true
        return displayPath(target.canonicalFile).startsWith(displayPath(source.canonicalFile))
    }

    private fun displayPath(file: File): Path =
        File(RootScanner.toDisplay(file.toPath().normalize().toString())).toPath()

    fun copyWithoutOverwrite(source: File, target: File, removeSource: Boolean = false): CopyResult {
        val created = LinkedHashMap<Path, BasicFileAttributes?>()
        val copied = if (removeSource) LinkedHashMap<Path, BasicFileAttributes?>() else null
        val sourceRoot = source.toPath()
        val targetRoot = target.toPath()
        try {
            if (overlapsSource(source, target)) return CopyResult.FAILED
            val pending = ArrayDeque<Pair<Path, Path>>()
            pending.add(sourceRoot to targetRoot)
            while (pending.isNotEmpty()) {
                val (from, to) = pending.removeLast()
                val attributes = readAttributes(from)
                copied?.put(from, attributes)
                when {
                    attributes.isDirectory -> {
                        val children = Files.newDirectoryStream(from).use { it.toList() }
                        Files.createDirectory(to)
                        rememberCreated(to, created)
                        children.forEach { child -> pending.add(child to to.resolve(child.fileName)) }
                    }
                    attributes.isSymbolicLink -> {
                        Files.createSymbolicLink(to, Files.readSymbolicLink(from))
                        rememberCreated(to, created)
                    }
                    attributes.isRegularFile -> {
                        Files.newInputStream(from, NOFOLLOW_LINKS).use { input ->
                            Files.newOutputStream(to, CREATE_NEW, WRITE).use { output ->
                                rememberCreated(to, created)
                                input.copyTo(output, 65_536)
                            }
                        }
                    }
                    else -> throw java.io.IOException("Unsupported source entry: $from")
                }
            }
        } catch (_: Exception) {
            return if (removeCreated(targetRoot, created)) CopyResult.FAILED else CopyResult.PARTIAL
        }
        // If the source changed during the copy, keep the completed destination as well.
        if (copied != null && !removeCopied(sourceRoot, copied)) return CopyResult.PARTIAL
        return CopyResult.SUCCESS
    }

    private fun removeCopied(root: Path, copied: Map<Path, BasicFileAttributes?>): Boolean {
        return runCatching {
            if (copied.any { (path, attributes) ->
                    !parentsMatch(root, path, copied) || !sameEntry(path, attributes, checkModified = true)
                }
            ) return@runCatching false
            for ((path, attributes) in copied.entries.reversed()) {
                if (!parentsMatch(root, path, copied) ||
                    !sameEntry(path, attributes, checkModified = attributes?.isDirectory != true)
                ) return@runCatching false
                // Remove only entries that were copied. delete() leaves newly populated directories.
                Files.delete(path)
            }
            true
        }.getOrDefault(false)
    }

    private fun readAttributes(path: Path): BasicFileAttributes =
        Files.readAttributes(path, BasicFileAttributes::class.java, NOFOLLOW_LINKS)

    private fun rememberCreated(path: Path, created: MutableMap<Path, BasicFileAttributes?>) {
        // Record the newly created path even if its attributes cannot be read.
        created[path] = runCatching { readAttributes(path) }.getOrNull()
    }

    private fun removeCreated(root: Path, created: Map<Path, BasicFileAttributes?>): Boolean {
        var complete = true
        for ((path, attributes) in created.entries.reversed()) {
            val removed = runCatching {
                if (Files.notExists(path, NOFOLLOW_LINKS)) return@runCatching true
                if (!parentsMatch(root, path, created) || !sameEntry(path, attributes)) {
                    return@runCatching false
                }
                // A non-empty directory can contain an entry created by somebody else.
                Files.deleteIfExists(path)
                true
            }.getOrDefault(false)
            if (!removed) complete = false
        }
        return complete
    }

    private fun parentsMatch(root: Path, path: Path, entries: Map<Path, BasicFileAttributes?>): Boolean =
        generateSequence(path.parent) { it.parent }
            .takeWhile { it.startsWith(root) }
            .all { sameEntry(it, entries[it], requireDirectory = true) }

    private fun sameEntry(
        path: Path,
        original: BasicFileAttributes?,
        requireDirectory: Boolean = false,
        checkModified: Boolean = false,
    ): Boolean {
        if (original == null) return false
        val current = readAttributes(path)
        if (requireDirectory && !current.isDirectory) return false
        if (current.isDirectory != original.isDirectory ||
            current.isSymbolicLink != original.isSymbolicLink ||
            current.isRegularFile != original.isRegularFile
        ) return false
        if (checkModified && (original.size() != current.size() ||
                    original.lastModifiedTime() != current.lastModifiedTime())
        ) return false
        val fileKey = original.fileKey()
        return if (fileKey != null) fileKey == current.fileKey()
            else original.creationTime() == current.creationTime()
    }
}
