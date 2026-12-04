package com.viewfile.viewfile.core

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.util.Log
import java.io.File

/**
 * V4 可重建索引。路径由 parent 链还原；目录对账水位独立于展示用 mtime。
 * 每个版本有独立的 SQLite 文件与 WAL，活动文件由原子指针选择。
 */
object Db {
    private const val TAG = "ViewFile/Db"
    const val MAIN = "index-v4-bootstrap.db"
    private const val SCHEMA = "v4-parentid-directory-state"
    private val generationName = Regex("index-v4-[0-9a-f-]{36}\\.db")

    private const val ENTRY_SQL =
        "CREATE TABLE IF NOT EXISTS entry(" +
                "id INTEGER PRIMARY KEY, parent_id INTEGER NOT NULL, name TEXT NOT NULL," +
                "type INTEGER NOT NULL, size INTEGER NOT NULL DEFAULT 0," +
                "mtime INTEGER NOT NULL DEFAULT 0)"

    private fun pointer(context: Context) =
        android.util.AtomicFile(context.getDatabasePath("index-v4.active"))

    @Synchronized
    private fun activeName(context: Context): String = try {
        pointer(context).readFully().toString(Charsets.UTF_8).trim()
            .takeIf { generationName.matches(it) && context.getDatabasePath(it).isFile } ?: MAIN
    } catch (_: java.io.IOException) {
        MAIN
    }

    fun openActiveOrBootstrap(context: Context): SQLiteDatabase = try {
        openDb(context, activeName(context))
    } catch (t: android.database.sqlite.SQLiteException) {
        Log.w(TAG, "active cache is unreadable, rebuild required", t)
        discardUnreadable(context)
    } catch (t: IllegalStateException) {
        Log.w(TAG, "active cache has invalid schema, rebuild required", t)
        discardUnreadable(context)
    }

    /**
     * 删掉的必须是打不开的那个文件。指针指向的代次损坏时，只删兜底库没有用：
     * 指针下一次仍选中坏文件，每次启动都重复失败，还会顺手清空上一轮写进兜底库的东西。
     */
    private fun discardUnreadable(context: Context): SQLiteDatabase {
        context.deleteDatabase(activeName(context))
        return openDb(context, MAIN)
    }

    fun newBuildName(): String = "index-v4-" + java.util.UUID.randomUUID() + ".db"

    fun openDb(context: Context, name: String = activeName(context)): SQLiteDatabase {
        val db = context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null)
        try {
            db.setForeignKeyConstraintsEnabled(true)
            check(db.enableWriteAheadLogging()) { "Unable to enable V4 index WAL" }
            db.execSQL("PRAGMA synchronous=NORMAL")
            if (name == MAIN && db.version == 0) {
                createSchema(db, withIndex = true)
                db.version = 4
            }
            check(db.version == 4 && getMeta(db, "schema") == SCHEMA) { "Invalid V4 index: $name" }
            return db
        } catch (t: Throwable) {
            db.close()
            throw t
        }
    }

    internal fun createSchema(db: SQLiteDatabase, withIndex: Boolean) {
        db.execSQL(ENTRY_SQL)
        db.execSQL("CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT)")
        db.execSQL("CREATE TABLE IF NOT EXISTS dir_sync(" +
                "id INTEGER PRIMARY KEY REFERENCES entry(id) ON DELETE CASCADE," +
                "listed_mtime INTEGER NOT NULL)")
        setMeta(db, "schema", SCHEMA)
        if (withIndex) createParentIndex(db)
    }

    internal fun createParentIndex(db: SQLiteDatabase) {
        db.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS idx_entry_parent_name ON entry(parent_id,name)")
    }

    internal fun checkpoint(db: SQLiteDatabase) {
        db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)", null).use { cursor ->
            check(cursor.moveToFirst() && cursor.getInt(0) == 0 &&
                    cursor.getInt(1) == cursor.getInt(2)) { "Index WAL checkpoint failed" }
        }
    }

    /** 引擎在单写线程上验证新库和快照后调用，旧库无需先关闭或删除。 */
    @Synchronized
    fun activate(context: Context, name: String) {
        check(generationName.matches(name))
        val active = pointer(context)
        val stream = active.startWrite()
        try {
            stream.write(name.toByteArray(Charsets.UTF_8))
            active.finishWrite(stream)
        } catch (t: Throwable) {
            active.failWrite(stream)
            throw t
        }
        check(activeName(context) == name) { "Index generation activation failed" }
    }

    /** 清除已失效的 app 索引缓存。 */
    fun cleanObsolete(context: Context, keep: String, cleanLegacy: Boolean) {
        val files = context.getDatabasePath(keep).parentFile?.listFiles() ?: return
        val legacy = if (cleanLegacy) setOf("index.db", "index-new.db") else emptySet()
        val names = files.map {
            it.name.removeSuffix("-wal").removeSuffix("-shm").removeSuffix("-journal")
        }.toSet()
        for (name in names) {
            if (name != keep && (generationName.matches(name) || name == MAIN || name in legacy)) {
                context.deleteDatabase(name)
            }
        }
    }

    fun sizeBytes(context: Context): Long {
        val main = context.getDatabasePath(activeName(context))
        return listOf("", "-wal", "-shm").sumOf { File(main.path + it).length() }
    }

    fun vacuum(db: SQLiteDatabase, context: Context, pageSize: Int?): Map<String, Any?> {
        return try {
            val t0 = System.currentTimeMillis()
            if (pageSize != null) db.execSQL("PRAGMA page_size=$pageSize")
            db.execSQL("VACUUM")
            checkpoint(db)
            mapOf(
                "ok" to true,
                "elapsedMs" to (System.currentTimeMillis() - t0),
                "bytes" to sizeBytes(context),
            )
        } catch (t: Throwable) {
            mapOf("ok" to false, "error" to (t.message ?: t.toString()))
        }
    }

    private fun pragma(db: SQLiteDatabase, sql: String) {
        db.rawQuery(sql, null).use { it.moveToFirst() }
    }

    fun getMeta(db: SQLiteDatabase, key: String): String? =
        db.rawQuery("SELECT v FROM meta WHERE k=?", arrayOf(key)).use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }

    fun setMeta(db: SQLiteDatabase, key: String, value: String) {
        db.execSQL("INSERT OR REPLACE INTO meta(k,v) VALUES(?,?)", arrayOf(key, value))
    }

    /** 标成待重建，继续保留上一代数据库直到新一代完成。 */
    fun resetForRebuild(db: SQLiteDatabase) {
        try {
            db.execSQL("DELETE FROM meta WHERE k='scan_cfg'")
        } catch (t: Throwable) {
            Log.w(TAG, "mark for rebuild failed: " + t.message)
        }
    }

    /** 删除某目录的整棵子树（含自身），返回删除条数 */
    fun deleteSubtree(db: SQLiteDatabase, id: Long): Int {
        val c = db.rawQuery(
            "WITH RECURSIVE del(id) AS (SELECT ? UNION ALL " +
                    "SELECT e.id FROM entry e JOIN del ON e.parent_id = del.id) " +
                    "SELECT COUNT(*) FROM entry WHERE id IN (SELECT id FROM del)",
            arrayOf(id.toString())
        )
        val n = if (c.moveToFirst()) c.getInt(0) else 0
        c.close()
        db.execSQL(
            "DELETE FROM entry WHERE id IN (WITH RECURSIVE del(id) AS (SELECT ? UNION ALL " +
                    "SELECT e.id FROM entry e JOIN del ON e.parent_id = del.id) SELECT id FROM del)",
            arrayOf(id.toString())
        )
        return n
    }
}

/** 扫描器统一输出接口：全量构建（IndexBuilder）与未来的增量写入共用 */
interface IndexSink {
    fun add(path: String, parent: String, name: String, isDir: Boolean, size: Long, mtime: Long)
}
