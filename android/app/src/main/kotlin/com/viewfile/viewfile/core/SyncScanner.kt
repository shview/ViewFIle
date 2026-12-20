package com.viewfile.viewfile.core

import android.database.sqlite.SQLiteDatabase
import android.util.Log
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.attribute.BasicFileAttributes
import java.util.ArrayDeque
import java.util.concurrent.ExecutorService

internal data class DirectoryProbeStamp(val generation: Long, val operation: Long, val hint: Long)

internal data class DirectorySyncResult(
    val added: Int,
    val removed: Int,
    val updated: Int,
    val dirs: Int,
    val completed: Boolean,
    val elapsedMs: Long,
    val deferred: Int,
)

/** Probe workers collect complete listings. The index writer is entered only for reconciliation. */
internal class SyncScanner(
    private val db: SQLiteDatabase,
    private val index: SearchIndex,
    private val writer: ExecutorService,
    private val capture: () -> DirectoryProbeStamp,
    private val stillCurrent: (DirectoryProbeStamp, String) -> Boolean,
    private val shouldStop: () -> Boolean,
    private val onChanged: (directoryChanged: Boolean, needsFold: Boolean) -> Unit,
    private val scope: IndexScope = IndexScope.DEFAULT,
    /** 把这次事务的变更喂给内存索引；返回 false 表示增量表达不了，需要折叠。 */
    private val onIndexDelta: (IndexDelta) -> Boolean = { false },
) {
    private data class Applied(val complete: Boolean, val newDirs: Set<String>)
    private data class Existing(val id: Long, val dir: Boolean, val size: Long, val mtime: Long)

    private val started = System.currentTimeMillis()
    private var added = 0
    private var removed = 0
    private var updated = 0
    private var dirs = 0

    /** 增量跟不上（超阈值、父行定位不到）时置位，由 [onChanged] 上报给引擎去折叠。 */
    private var needsFold = false

    private fun result(completed: Boolean, deferred: Int = 0) =
        DirectorySyncResult(added, removed, updated, dirs, completed,
            System.currentTimeMillis() - started, deferred)

    fun shared(
        root: String,
        skip: Set<String>,
        targets: List<String>?,
        yieldToDirty: (() -> Boolean)? = null,
    ): DirectorySyncResult {
        val queue = ArrayDeque<String>()
        val queued = HashSet<String>()
        fun enqueue(path: String) {
            if (path !in skip && scope.allowsDirectory(path) && queued.add(path)) queue.addLast(path)
        }
        val configuredRoot = root != RootScanner.FUSE_SDCARD
        if (configuredRoot) {
            val stamp = capture()
            val present = sharedRootPresent(root) ?: return result(false)
            if (!syncConfiguredRoot(stamp, root, present)) return result(false)
            if (!present) return result(true)
        }
        if (targets == null) enqueue(root) else {
            for (target in targets) {
                nearestIndexedDirectory(target, root)?.let(::enqueue)
                enqueue(target)
            }
        }
        var completed = true
        var visited = 0
        fun yielded(): DirectorySyncResult {
            Log.i(TAG, "shared full probe yielded to exact changes after $visited dirs")
            return result(false, queue.size)
        }
        while (queue.isNotEmpty() && !shouldStop()) {
            if (yieldToDirty?.invoke() == true) return yielded()
            if (++visited > 512 && targets != null) return result(false, queue.size)
            val path = queue.removeFirst()
            if (index.dirId(path) == null) {
                // A parent listed later in this round may discover the directory.
                queued.remove(path)
                continue
            }
            val folder = File(path)
            val stamp = capture()
            val before = folder.lastModified()
            val files = folder.listFiles()
            if (files == null) {
                if (folder.exists() || path == root) completed = false
                continue
            }
            val changed = targets != null || before != index.dirMtime(path)
            if (!changed) {
                for (i in files.indices) {
                    if ((i and 63) == 0 && yieldToDirty?.invoke() == true) return yielded()
                    val file = files[i]
                    if (scope.allowsDirectory(file.path) &&
                        Files.isDirectory(file.toPath(), LinkOption.NOFOLLOW_LINKS)) enqueue(file.path)
                }
                continue
            }
            val children = try {
                files.mapIndexedNotNull { i, file ->
                    if ((i and 63) == 0 && yieldToDirty?.invoke() == true) return yielded()
                    if (!scope.allowsDirectory(file.path)) return@mapIndexedNotNull null
                    val attrs = Files.readAttributes(file.toPath(), BasicFileAttributes::class.java,
                        LinkOption.NOFOLLOW_LINKS)
                    if (!attrs.isDirectory && (!attrs.isRegularFile || !scope.allowsFile(file.name))) {
                        return@mapIndexedNotNull null
                    }
                    SyncChild(file.name, attrs.isDirectory, if (attrs.isDirectory) 0 else attrs.size(),
                        attrs.lastModifiedTime().toMillis())
                }
            } catch (_: IOException) {
                completed = false
                continue
            } catch (_: SecurityException) {
                completed = false
                continue
            }
            if (before != folder.lastModified()) {
                completed = false
                continue
            }
            val protected = skip.filter { dirtyParent(it) == path }.map { it.substringAfterLast('/') }.toSet()
            val applied = reconcile(stamp, listOf(SyncListing(path, before, children)), protected)
            completed = completed && applied.complete
            if (targets == null) {
                for (child in children) {
                    if (child.dir) enqueue("$path/" + child.name)
                }
            } else {
                for (newDir in applied.newDirs) enqueue(newDir)
            }
        }
        return result(completed && queue.isEmpty(), queue.size)
    }

    fun privileged(area: Area, targets: List<String>?): DirectorySyncResult {
        if (area.optionalRoot) {
            val stamp = capture()
            val present = privilegedRootPresent(area) ?: return result(false)
            if (!syncConfiguredRoot(stamp, area.display, present)) return result(false)
            if (!present) return result(true)
        }
        val paths = if (targets == null) discoverChangedDirectories(area) ?: return result(false) else {
            buildSet {
                for (target in targets) {
                    nearestIndexedDirectory(target, area.display)?.let(::add)
                    add(target)
                }
            }.toList()
        }
        val queue = ArrayDeque<String>()
        val queued = HashSet<String>()
        fun enqueue(path: String) {
            val relativeDepth = path.count { it == '/' } - area.display.count { it == '/' }
            if ((area.depth <= 0 || relativeDepth < area.depth) && scope.allowsDirectory(path) &&
                queued.add(path)) queue.addLast(path)
        }
        for (path in paths) enqueue(path)
        var visited = 0
        var completed = true
        var failures = 0
        val unstableRetries = HashMap<String, Int>()
        while (queue.isNotEmpty() && !shouldStop()) {
            if (visited >= MAX_PRIVILEGED_DIRS) return result(targets == null && completed, queue.size)
            val pathsInBatch = ArrayList<String>()
            while (queue.isNotEmpty() && pathsInBatch.size < PRIVILEGED_BATCH_SIZE &&
                visited < MAX_PRIVILEGED_DIRS) {
                pathsInBatch.add(queue.removeFirst())
                visited++
            }
            val stamp = capture()
            val collected = readPrivilegedListings(area, pathsInBatch)
            if (collected == null) {
                completed = false
                if (++failures >= 2) break
                continue
            }
            failures = 0
            val (listings, missing, unstable) = collected
            // 守卫只管定点重列：一次事件触发的重列不能凭一份列举删掉大半个目录。
            // 全量那一遍就是确认，必须应用，否则合法的大批删除会让同步永远完不成。
            val applied = reconcile(stamp, listings, guardLargeDeletion = targets != null)
            completed = completed && applied.complete
            for (path in missing) {
                // A successful listing of its parent is the evidence for a deletion.
                val parent = dirtyParent(path) ?: continue
                if (inRoot(parent, area.display) && parent !in queued) enqueue(parent)
                else if (path == area.display) completed = false
            }
            for (path in pathsInBatch) {
                if (index.dirId(path) == null) queued.remove(path)
            }
            for (path in unstable) {
                // 列举的时候它还在变（安装、解压中的目录很常见）：排到队尾再列一次，
                // 连续几次都稳不下来就留到下一次同步，不让一个活跃目录拖住整轮。
                if ((unstableRetries[path] ?: 0) >= MAX_UNSTABLE_RETRIES) completed = false
                else {
                    unstableRetries[path] = (unstableRetries[path] ?: 0) + 1
                    queued.remove(path)
                    enqueue(path)
                }
            }
            for (path in applied.newDirs) enqueue(path)
        }
        return result(completed && queue.isEmpty(), queue.size)
    }

    private fun discoverChangedDirectories(area: Area): List<String>? {
        val root = area.display
        val actual = HashMap<String, Long>()
        val parser = RootBinaryRecordParser { record ->
            val path = RootScanner.mapDisplay(record.rawPath, area.raw, area.display)
            check(record.type == "directory" && inRoot(path, root))
            if (scope.allowsDirectory(path)) check(actual.put(path, record.mtimeMs) == null)
        }
        val result = PrivShell.runBinary(rootScanCommand(area, directoriesOnly = true, scope = scope), 30_000L, parser::accept)
        if (!result.ok || result.err.isNotBlank() ||
            runCatching { parser.finish() }.isFailure || root !in actual) {
            Log.w(TAG, "privileged directory discovery incomplete: area=$root rc=" + result.code)
            return null
        }
        val changed = actual.keys.filterTo(HashSet()) { index.dirMtime(it) != actual[it] }
        // A path absent from discovery only makes a surviving parent eligible for relisting.
        for (path in index.directoryPaths()) {
            if (!inRoot(path, root) || path in actual) continue
            val parent = dirtyParent(path)
            if (parent in actual) changed.add(parent!!)
        }
        return changed.sortedWith(compareBy(String::length, { it }))
    }

    /** 一次 su 列一批目录；stderr 有输出（find、stat 读不到）一律算这一批失败。 */
    private fun readPrivilegedListings(area: Area, paths: List<String>): PrivilegedListings? {
        val rawDirs = paths.map { RootScanner.mapDisplay(it, area.display, area.raw) }
        val listings = PrivilegedBatchListingParser(paths.toSet()) {
            RootScanner.mapDisplay(it, area.raw, area.display)
        }
        val parser = RootBinaryRecordParser(listings::accept)
        val result = PrivShell.runBinary(
            privilegedBatchListingCommand(area, rawDirs, scope), 15_000L, parser::accept)
        if (!result.ok || result.err.isNotBlank()) return null
        return runCatching {
            parser.finish()
            val collected = listings.finish()
            if (scope.excludedDirectories.isEmpty() && scope.excludedExtensions.isEmpty()) {
                return@runCatching collected
            }
            collected.copy(listings = collected.listings.map { listing ->
                listing.copy(children = listing.children.filter { child ->
                    scope.allowsDirectory("${listing.path}/${child.name}") &&
                        (child.dir || scope.allowsFile(child.name))
                })
            })
        }.getOrNull()
    }

    private fun sharedRootPresent(root: String): Boolean? {
        return try {
            Files.readAttributes(File(root).toPath(), BasicFileAttributes::class.java,
                LinkOption.NOFOLLOW_LINKS).isDirectory
        } catch (_: NoSuchFileException) {
            // Confirm absence through the nearest surviving parent before deleting indexed data.
            var child = File(root)
            while (child.path != RootScanner.FUSE_SDCARD) {
                val parent = child.parentFile ?: break
                val names = parent.list()
                if (names != null) return child.name !in names
                if (parent.exists()) break
                child = parent
            }
            null
        } catch (_: IOException) {
            null
        } catch (_: SecurityException) {
            null
        }
    }

    private fun syncConfiguredRoot(stamp: DirectoryProbeStamp, root: String, present: Boolean): Boolean {
        if ((index.dirId(root) != null) == present) return true
        return writer.submit<Boolean> {
            if (!stillCurrent(stamp, root)) return@submit false
            val known = index.dirId(root)
            if ((known != null) == present) return@submit true
            val delta = IndexDelta()
            if (known != null) {
                db.beginTransactionNonExclusive()
                val deleted: Int
                val deletedDirectories: Int
                try {
                    deletedDirectories = countDirectories(known)
                    deleted = Db.deleteSubtree(db, known)
                    db.setTransactionSuccessful()
                } finally {
                    db.endTransaction()
                }
                index.pruneDirMaps(root)
                delta.removedSubtrees.add(known)
                removed += deleted
                dirs += deletedDirectories
            } else {
                val missing = ArrayDeque<String>()
                var path = root
                while (path != "/" && index.dirId(path) == null) {
                    missing.addFirst(path)
                    path = dirtyParent(path) ?: "/"
                }
                var parent = index.dirId(path) ?: 0L
                val inserted = LinkedHashMap<String, Long>()
                db.beginTransactionNonExclusive()
                try {
                    db.compileStatement("INSERT INTO entry(parent_id,name,type) VALUES(?,?,1)").use { insert ->
                        for (directory in missing) {
                            val name = directory.substringAfterLast('/')
                            insert.bindLong(1, parent)
                            insert.bindString(2, name)
                            val id = insert.executeInsert()
                            check(id > 0)
                            storeWatermark(id, 0)
                            delta.add(id, parent, name, isDir = true, size = 0, mtime = 0, path = directory)
                            parent = id
                            inserted[directory] = id
                        }
                    }
                    db.setTransactionSuccessful()
                } finally {
                    db.endTransaction()
                }
                for ((directory, id) in inserted) index.markDir(directory, id, 0)
                added += inserted.size
                dirs += inserted.size
            }
            if (!onIndexDelta(delta)) needsFold = true
            onChanged(true, needsFold)
            needsFold = false
            true
        }.get()
    }

    private fun nearestIndexedDirectory(path: String, root: String): String? {
        var current = path
        while (inRoot(current, root)) {
            if (index.dirId(current) != null) return current
            current = dirtyParent(current) ?: return null
        }
        return null
    }

    private fun reconcile(
        stamp: DirectoryProbeStamp,
        listings: List<SyncListing>,
        protected: Set<String> = emptySet(),
        guardLargeDeletion: Boolean = false,
    ): Applied {
        if (listings.isEmpty()) return Applied(true, emptySet())
        return writer.submit<Applied> {
            var valid = true
            val newDirs = LinkedHashSet<String>()
            val previous = added + removed + updated
            val previousDirs = dirs
            try {
                for (listing in listings) {
                    if (!stillCurrent(stamp, listing.path)) {
                        valid = false
                        continue
                    }
                    if (!applyDirectory(listing, protected, newDirs, guardLargeDeletion)) valid = false
                }
            } finally {
                val changed = added + removed + updated != previous
                val fold = needsFold
                needsFold = false
                if (changed || fold) onChanged(dirs != previousDirs, fold)
            }
            Applied(valid, newDirs)
        }.get()
    }

    private fun applyDirectory(
        listing: SyncListing,
        protected: Set<String>,
        newlyFound: MutableSet<String>,
        guardLargeDeletion: Boolean,
    ): Boolean {
        val parentId = index.dirId(listing.path) ?: return false
        val known = HashMap<String, Existing>()
        val marks = LinkedHashMap<String, SearchIndex.Directory>()
        val removedPaths = ArrayList<String>()
        val delta = IndexDelta()
        var addDelta = 0
        var removeDelta = 0
        var updateDelta = 0
        var dirDelta = 0
        db.beginTransactionNonExclusive()
        try {
            db.rawQuery("SELECT name,id,type,size,mtime FROM entry WHERE parent_id=?",
                arrayOf(parentId.toString())).use { cursor ->
                while (cursor.moveToNext()) {
                    known[cursor.getString(0)] = Existing(cursor.getLong(1), cursor.getInt(2) == 1,
                        cursor.getLong(3), cursor.getLong(4))
                }
            }
            if (guardLargeDeletion) {
                val current = listing.children.associateBy { it.name }
                val missing = known.count { (name, old) ->
                    name !in protected && current[name]?.dir != old.dir
                }
                if (shouldGuardScopedRelist(missing, known.size)) {
                    Log.w(TAG, "guarded privilege directory removal: missing=$missing known=" + known.size)
                    return false
                }
            }
            db.compileStatement("INSERT INTO entry(parent_id,name,type,size,mtime) VALUES(?,?,?,?,?)").use { insert ->
                db.compileStatement("UPDATE entry SET size=?,mtime=? WHERE id=?").use { update ->
                    for (child in listing.children) {
                        val previous = known.remove(child.name)
                        if (child.name in protected) continue
                        val path = listing.path + "/" + child.name
                        if (previous != null && previous.dir != child.dir) {
                            if (previous.dir) {
                                dirDelta += countDirectories(previous.id)
                                removeDelta += Db.deleteSubtree(db, previous.id)
                                removedPaths.add(path)
                                delta.removedSubtrees.add(previous.id)
                            } else {
                                db.execSQL("DELETE FROM entry WHERE id=?", arrayOf(previous.id))
                                removeDelta++
                                delta.removed.add(previous.id)
                            }
                        }
                        if (previous == null || previous.dir != child.dir) {
                            insert.bindLong(1, parentId)
                            insert.bindString(2, child.name)
                            insert.bindLong(3, if (child.dir) 1 else 0)
                            insert.bindLong(4, if (child.dir) 0 else child.size)
                            insert.bindLong(5, child.mtime)
                            val id = insert.executeInsert()
                            check(id > 0)
                            addDelta++
                            delta.add(id, parentId, child.name, child.dir,
                                if (child.dir) 0 else child.size, child.mtime, if (child.dir) path else null)
                            if (child.dir) {
                                storeWatermark(id, 0)
                                marks[path] = SearchIndex.Directory(id, 0)
                                dirDelta++
                            }
                        } else if (!child.dir && (previous.size != child.size || previous.mtime != child.mtime)) {
                            update.bindLong(1, child.size)
                            update.bindLong(2, child.mtime)
                            update.bindLong(3, previous.id)
                            update.executeUpdateDelete()
                            updateDelta++
                            delta.update(previous.id, child.size, child.mtime)
                        }
                    }
                }
            }
            for ((name, old) in known) {
                if (name in protected) continue
                if (old.dir) {
                    dirDelta += countDirectories(old.id)
                    removeDelta += Db.deleteSubtree(db, old.id)
                    removedPaths.add(listing.path + "/" + name)
                    delta.removedSubtrees.add(old.id)
                } else {
                    db.execSQL("DELETE FROM entry WHERE id=?", arrayOf(old.id))
                    removeDelta++
                    delta.removed.add(old.id)
                }
            }
            if (listing.mtime != index.dirMtime(listing.path)) {
                storeWatermark(parentId, listing.mtime)
                updateDelta += db.compileStatement("UPDATE entry SET mtime=? WHERE id=? AND mtime<>?").use { update ->
                    update.bindLong(1, listing.mtime)
                    update.bindLong(2, parentId)
                    update.bindLong(3, listing.mtime)
                    val changed = update.executeUpdateDelete()
                    // 目录行只动 mtime（size 恒为 0），覆盖记录照数据库的实际改动来。
                    if (changed > 0) delta.update(parentId, 0, listing.mtime)
                    changed
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        index.pruneDirMapsAll(removedPaths)
        for ((path, info) in marks) index.markDir(path, info.id, info.reconciledMtime)
        index.markDir(listing.path, parentId, listing.mtime)
        if (!delta.isEmpty() && !onIndexDelta(delta)) needsFold = true
        newlyFound.addAll(marks.keys)
        added += addDelta
        removed += removeDelta
        updated += updateDelta
        dirs += dirDelta
        return true
    }

    private fun storeWatermark(id: Long, mtime: Long) {
        db.execSQL("INSERT OR REPLACE INTO dir_sync(id,listed_mtime) VALUES(?,?)", arrayOf(id, mtime))
    }

    private fun countDirectories(id: Long): Int = db.rawQuery(
        "WITH RECURSIVE sub(id,type) AS (" +
            "SELECT id,type FROM entry WHERE id=? UNION ALL " +
            "SELECT e.id,e.type FROM entry e JOIN sub s ON e.parent_id=s.id) " +
            "SELECT COUNT(*) FROM sub WHERE type=1", arrayOf(id.toString()),
    ).use { cursor -> if (cursor.moveToFirst()) cursor.getInt(0) else 0 }

    companion object {
        private const val TAG = "ViewFile/Sync"
        private const val MAX_PRIVILEGED_DIRS = 2000
        /** 一次 su 调用列多少个目录。命令长度大约每个目录 100 字节，128 个远低于单个参数的上限。 */
        // 桌面中转一次往返约 87-100 毫秒，批量越大越省：256 个目录一次摊薄到每目录 ~0.4 毫秒。
internal const val PRIVILEGED_BATCH_SIZE = 256
        private const val MAX_UNSTABLE_RETRIES = 2
        internal fun inRoot(path: String, root: String): Boolean = path == root || path.startsWith("$root/")
    }
}
