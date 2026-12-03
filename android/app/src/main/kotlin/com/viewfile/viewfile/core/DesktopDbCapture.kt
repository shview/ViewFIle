package com.viewfile.viewfile.core

import android.database.sqlite.SQLiteDatabase

internal const val DESKTOP_CHANGE_LIMIT = 16_384

/** TEMP objects live on the primary connection. Setup, write transactions and drain use that connection. */
internal class DesktopDbCapture(val db: SQLiteDatabase) {
    data class Commit(val rows: List<DesktopRowChange>, val countDelta: Int)

    fun install() = transaction {
        db.execSQL("CREATE TEMP TABLE IF NOT EXISTS vf_desktop_rows(id INTEGER PRIMARY KEY, existed INTEGER NOT NULL)")
        db.execSQL("CREATE TEMP TABLE IF NOT EXISTS vf_desktop_count(n INTEGER NOT NULL)")
        db.execSQL("DELETE FROM temp.vf_desktop_count")
        db.execSQL("INSERT INTO temp.vf_desktop_count VALUES (0)")
        db.execSQL("DELETE FROM temp.vf_desktop_rows")
        for ((event, id, existed) in listOf(
            Triple("INSERT", "NEW.id", 0), Triple("UPDATE", "NEW.id", 1), Triple("DELETE", "OLD.id", 1),
        )) {
            db.execSQL(
                """
                CREATE TEMP TRIGGER IF NOT EXISTS vf_desktop_${event.lowercase()}
                AFTER $event ON main.entry
                WHEN (SELECT n FROM vf_desktop_count) <= $DESKTOP_CHANGE_LIMIT
                BEGIN
                    INSERT INTO vf_desktop_rows(id, existed)
                    SELECT $id, $existed WHERE NOT EXISTS (SELECT 1 FROM vf_desktop_rows WHERE id = $id);
                    UPDATE vf_desktop_count SET n = n + changes() WHERE changes() <> 0;
                END
                """.trimIndent(),
            )
        }
    }

    /** Returns null on overflow. Transactions rolled back by an index writer leave no changes. */
    fun drain(): Commit? = transaction {
        val count = db.rawQuery("SELECT n FROM temp.vf_desktop_count", null).use { cursor ->
            check(cursor.moveToFirst()) { "Desktop change counter is missing" }
            cursor.getInt(0)
        }
        if (count == 0) return@transaction Commit(emptyList(), 0)
        val result = if (count > DESKTOP_CHANGE_LIMIT) null else {
            val changed = ArrayList<DesktopRowChange>(count)
            var countDelta = 0
            db.rawQuery(
                "SELECT c.id,c.existed,e.parent_id,e.name,e.type,e.size,e.mtime " +
                    "FROM temp.vf_desktop_rows c LEFT JOIN main.entry e ON e.id=c.id ORDER BY c.id",
                null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val wasPresent = cursor.getInt(1) == 1
                    val row = if (cursor.isNull(2)) null else DesktopIndexRow(
                        cursor.getLong(2), cursor.getString(3), cursor.getInt(4) == 1,
                        cursor.getLong(5), cursor.getLong(6),
                    )
                    if (row != null || wasPresent) changed.add(DesktopRowChange(cursor.getLong(0), row))
                    if (row != null && !wasPresent) countDelta++
                    if (row == null && wasPresent) countDelta--
                }
            }
            Commit(changed, countDelta)
        }
        db.execSQL("DELETE FROM temp.vf_desktop_rows")
        db.execSQL("UPDATE temp.vf_desktop_count SET n = 0")
        result
    }

    fun close() = transaction {
        for (event in listOf("insert", "update", "delete")) {
            db.execSQL("DROP TRIGGER IF EXISTS temp.vf_desktop_$event")
        }
        db.execSQL("DROP TABLE IF EXISTS temp.vf_desktop_rows")
        db.execSQL("DROP TABLE IF EXISTS temp.vf_desktop_count")
    }

    private inline fun <T> transaction(block: () -> T): T {
        db.beginTransactionNonExclusive()
        try {
            val result = block()
            db.setTransactionSuccessful()
            return result
        } finally {
            db.endTransaction()
        }
    }
}
