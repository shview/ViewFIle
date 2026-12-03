package com.viewfile.viewfile.core

internal data class SyncChild(val name: String, val dir: Boolean, val size: Long, val mtime: Long)
internal data class SyncListing(val path: String, val mtime: Long, val children: List<SyncChild>)

internal data class PrivilegedListings(val listings: List<SyncListing>, val missing: List<String>)

/** Emits only directory groups with a matching self record and all requested boundaries. */
internal class PrivilegedListingParser(private val requested: Set<String>) {
    private val completed = HashSet<String>()
    private val listings = ArrayList<SyncListing>()
    private val missing = ArrayList<String>()
    private val children = LinkedHashMap<String, SyncChild>()
    private var current: String? = null
    private var mtime: Long? = null

    fun accept(record: RootBinaryRecord) {
        val path = RootScanner.toDisplay(record.rawPath)
        if (record.type == START || record.type == MISSING) {
            finishDirectory()
            check(path in requested && completed.add(path))
            if (record.type == MISSING) missing.add(path) else current = path
            return
        }
        check(current != null)
        val isDir = record.type == "directory"
        check(isDir || record.type.startsWith("regular"))
        if (path == current) {
            check(isDir && mtime == null)
            mtime = record.mtimeMs
        } else {
            check(dirtyParent(path) == current)
            val name = path.substringAfterLast('/')
            check(children.put(name, SyncChild(name, isDir, record.size, record.mtimeMs)) == null)
        }
    }

    fun finish(): PrivilegedListings {
        finishDirectory()
        check(completed == requested)
        return PrivilegedListings(listings.toList(), missing.toList())
    }

    private fun finishDirectory() {
        val path = current ?: return
        listings.add(SyncListing(path, checkNotNull(mtime), children.values.toList()))
        current = null
        mtime = null
        children.clear()
    }

    companion object {
        const val START = "viewfile-listing-start"
        const val MISSING = "viewfile-listing-missing"
    }
}
