package com.viewfile.viewfile.core

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.util.Log
import java.io.File

/** 在独立的 SQLite 代际文件中分批构建索引，发布交给 Engine。 */
class IndexBuilder(private val context: Context, private val compact: Boolean = false) : IndexSink {
    val name = Db.newBuildName()
    private lateinit var db: SQLiteDatabase
    private val insert = lazy {
        db.compileStatement("INSERT OR IGNORE INTO entry(parent_id,name,type,size,mtime) VALUES(?,?,?,?,?)")
    }
    private val dirIds = HashMap<String, Long>(1 shl 16)
    private var chainCalls = 0L
    private var abandoned = false
    var files = 0
        private set
    var dirs = 0
        private set

    fun begin() {
        abandoned = false
        db = context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null)
        // 紧凑模式：8KB 页（B 树更浅，库约小 5-8%）；建库时设置才对空库立即生效
        if (compact) db.execSQL("PRAGMA page_size=8192")
        // journal_mode 返回结果行，必须走 rawQuery（A16 起 execSQL 拒绝带返回行的语句）。
        // 实测 journal=OFF 在百万级构建时触发 SQLITE_CORRUPT，WAL 稳定且构建库用完即删
        db.rawQuery("PRAGMA journal_mode=WAL", null).use { it.moveToFirst() }
        db.execSQL("PRAGMA synchronous=NORMAL")
        // temp_store=MEMORY 在百万级 CREATE INDEX 排序时触发 SQLITE_CORRUPT（实测），用默认文件排序
        db.execSQL("PRAGMA cache_size=-65536")
        Db.createSchema(db, withIndex = false)
        db.setForeignKeyConstraintsEnabled(true)
        db.version = 4
        db.beginTransaction()
    }

    private var pendingInTx = 0L

    override fun add(path: String, parent: String, name: String, isDir: Boolean, size: Long, mtime: Long) {
        if (isDir && dirIds.containsKey(path)) return  // 双扫描器重叠区去重
        val pid = dirIds[parent] ?: ensureDirChain(parent)
        // 百万级单巨型事务在部分设备上触发 SQLITE_CORRUPT：每 20 万条分批提交
        if (++pendingInTx >= 200000L) {
            pendingInTx = 0
            db.setTransactionSuccessful()
            db.endTransaction()
            db.beginTransaction()
        }
        val st = insert.value
        st.bindLong(1, pid)
        st.bindString(2, name)
        st.bindLong(3, if (isDir) 1 else 0)
        st.bindLong(4, size)
        st.bindLong(5, mtime)
        val id = st.executeInsert()
        if (isDir) {
            dirIds[path] = id
            dirs++
        } else {
            files++
        }
    }

    /** 路径链上缺失的祖先目录逐级补建（如首次遇到 /data/data 时补 / 与 /data） */
    private fun ensureDirChain(path: String): Long {
        // 防御：无前导斜杠的路径会让 while 循环永不终止（substringBeforeLast 无斜杠时原样返回）
        if (!path.startsWith("/")) return 0L
        chainCalls++
        if (chainCalls <= 5L || chainCalls % 20000L == 1L) {
            Log.w("ViewFile/Build", "ensureDirChain x$chainCalls last=$path dirIds=${dirIds.size}")
        }
        // 自根向下补建
        val segs = ArrayList<String>()
        var p = path
        while (p != "/" && p.isNotEmpty()) {
            segs.add(0, p.substringAfterLast('/'))
            p = p.substringBeforeLast('/')
            if (p.isEmpty()) p = "/"
        }
        var pid = 0L
        var cur = ""
        for (seg in segs) {
            cur = if (cur == "/" || cur.isEmpty()) "/$seg" else "$cur/$seg"
            val known = dirIds[cur]
            if (known != null) {
                pid = known
                continue
            }
            val st = insert.value
            st.bindLong(1, pid)
            st.bindString(2, seg)
            st.bindLong(3, 1)
            st.bindLong(4, 0L)
            st.bindLong(5, 0L)
            val id = st.executeInsert()
            dirIds[cur] = id
            dirs++
            pid = id
        }
        return pid
    }

    class Stats(val files: Int, val dirs: Int, val commitMs: Long, val indexMs: Long)

    data class AbandonReport(val transactionEnded: Boolean, val deleted: Int, val errors: Int)

    /** 扫描失败时回滚活动事务、关闭句柄并 best-effort 删除构建库全部 sidecar。 */
    fun abandon(): AbandonReport {
        if (abandoned) {
            val cleanup = deleteBuildArtifacts(context.getDatabasePath(name))
            return AbandonReport(false, cleanup.deleted, cleanup.errors)
        }
        abandoned = true
        var ended = false
        var deleted = 0
        var errors = 0
        if (this::db.isInitialized) {
            try {
                if (db.isOpen && db.inTransaction()) {
                    db.endTransaction() // no setTransactionSuccessful: rollback current batch
                    ended = true
                }
            } catch (t: Throwable) {
                errors++
                Log.w("ViewFile/Build", "abandon rollback failed: ${t.message}")
            }
            if (insert.isInitialized()) {
                try { insert.value.close() } catch (t: Throwable) {
                    errors++
                    Log.w("ViewFile/Build", "abandon statement close failed: ${t.message}")
                }
            }
            try { if (db.isOpen) db.close() } catch (t: Throwable) {
                errors++
                Log.w("ViewFile/Build", "abandon db close failed: ${t.message}")
            }
        }
        val cleanup = deleteBuildArtifacts(context.getDatabasePath(name))
        deleted += cleanup.deleted
        errors += cleanup.errors
        Log.i("ViewFile/Build", "abandon endedTx=$ended deleted=$deleted errors=$errors")
        return AbandonReport(ended, deleted, errors)
    }

    /** 完成并校验候选库；活动指针仍指向上一代。 */
    fun finish(scanConfig: String, indexScope: IndexScope = IndexScope.DEFAULT): Stats {
        val t1 = System.currentTimeMillis()
        Db.setMeta(db, "scan_cfg", scanConfig)
        Db.setMeta(db, "index_scope", indexScope.toStorage())
        db.setTransactionSuccessful()
        db.endTransaction()
        val commitMs = System.currentTimeMillis() - t1

        val t2 = System.currentTimeMillis()
        if (insert.isInitialized()) insert.value.close()
        Db.createParentIndex(db)
        db.rawQuery("PRAGMA quick_check(1)", null).use { cursor ->
            check(cursor.moveToFirst() && cursor.getString(0) == "ok") {
                "New index failed SQLite quick_check"
            }
        }
        Db.checkpoint(db)
        db.close()
        val indexMs = System.currentTimeMillis() - t2
        Log.i("ViewFile/Build", "candidate +$files files +$dirs dirs, commit=$commitMs ms, index=$indexMs ms")
        return Stats(files, dirs, commitMs, indexMs)
    }

}

internal fun buildArtifacts(build: File): List<File> =
    listOf("", "-wal", "-shm", "-journal").map { File(build.path + it) }

internal data class ArtifactCleanup(val deleted: Int, val errors: Int)

internal fun deleteBuildArtifacts(build: File): ArtifactCleanup {
    var deleted = 0
    var errors = 0
    for (file in buildArtifacts(build)) {
        if (!file.exists()) continue
        if (file.delete()) deleted++ else errors++
    }
    return ArtifactCleanup(deleted, errors)
}
