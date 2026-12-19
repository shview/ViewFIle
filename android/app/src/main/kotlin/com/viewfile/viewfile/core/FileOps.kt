package com.viewfile.viewfile.core

import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.util.Log
import androidx.core.content.FileProvider
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.ArrayDeque

/**
 * 文件操作：打开/分享（只读，走 FileProvider）；
 * 重命名/删除（写操作，调用方必须已经过 UI 二次确认）。
 * 所有 DB 同步都用 substr 前缀精确匹配（避免 LIKE 通配符歧义与误删兄弟目录）。
 */
object FileOps {
    private const val TAG = "ViewFile/Ops"

    // ---------- 只读操作 ----------

    /** APK 安装：root/Shizuku 走 pm（静默），无特权回退系统安装器 */
    fun installApk(context: Context, path: String): Map<String, Any?> {
        val tier = PrivShell.tier()
        if (tier != PrivShell.Tier.NONE) {
            val raw = RootScanner.toRaw(path)
            val res = PrivShell.run("pm install -r -t ${shq(raw)}", timeoutMs = 120000)
            val ok = res.ok && res.out.contains("Success")
            return if (ok) mapOf("ok" to true, "mode" to tier.name)
            else mapOf("ok" to false, "error" to res.out.trim().take(300).ifBlank { "rc=${res.code} ${res.err.take(120)}" })
        }
        // 无特权：拉起系统安装器
        return try {
            val f = File(path)
            if (!f.isFile || !f.canRead()) return mapOf("ok" to false, "error" to "无法读取该 APK")
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uriFor(context, f), "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
            mapOf("ok" to true, "mode" to "INTENT")
        } catch (t: Throwable) {
            mapOf("ok" to false, "error" to (t.message ?: t.toString()))
        }
    }

    /** 哈希校验：直读单遍三摘要；不可直读时 root 走 md5sum/sha1sum/sha256sum。
     *  onProgress 每约 4MB 回调一次（done, total），root 分支无进度。 */
    fun hashFile(
        path: String,
        onProgress: (Long, Long) -> Unit = { _, _ -> },
    ): Map<String, Any?> {
        val f = File(path)
        val t0 = System.currentTimeMillis()
        if (f.isFile && f.canRead()) {
            return try {
                val md5 = java.security.MessageDigest.getInstance("MD5")
                val sha1 = java.security.MessageDigest.getInstance("SHA-1")
                val sha256 = java.security.MessageDigest.getInstance("SHA-256")
                val total = f.length()
                var done = 0L
                var lastReport = 0L
                f.inputStream().use { ins ->
                    val buf = ByteArray(1 shl 16)
                    while (true) {
                        val r = ins.read(buf)
                        if (r < 0) break
                        md5.update(buf, 0, r)
                        sha1.update(buf, 0, r)
                        sha256.update(buf, 0, r)
                        done += r
                        if (done - lastReport >= (4 shl 20) || done >= total) {
                            lastReport = done
                            onProgress(done, total)
                        }
                    }
                }
                mapOf(
                    "ok" to true,
                    "md5" to hex(md5.digest()),
                    "sha1" to hex(sha1.digest()),
                    "sha256" to hex(sha256.digest()),
                    "size" to total,
                    "elapsedMs" to (System.currentTimeMillis() - t0),
                )
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: t.toString()))
            }
        }
        if (PrivShell.tier() == PrivShell.Tier.ROOT) {
            val raw = RootScanner.toRaw(path)
            val res = PrivShell.run(
                "md5sum ${shq(raw)} && sha1sum ${shq(raw)} && sha256sum ${shq(raw)}",
                timeoutMs = 300000,
            )
            if (res.ok) {
                val lines = res.out.trim().lines()
                fun field(i: Int) = lines.getOrNull(i)?.split(Regex("\\s+"))?.firstOrNull()
                return mapOf(
                    "ok" to true,
                    "md5" to field(0),
                    "sha1" to field(1),
                    "sha256" to field(2),
                    "size" to f.length(),
                    "elapsedMs" to (System.currentTimeMillis() - t0),
                )
            }
            return mapOf("ok" to false, "error" to "读取失败: rc=${res.code}")
        }
        return mapOf("ok" to false, "error" to "无权限读取该文件")
    }

    /** APK 元信息：PackageManager 优先；返回 null（部分 ROM 对 FUSE 路径异常）
     *  时用自写 AXML 解析器直读 AndroidManifest.xml（只要文件可读必成） */
    fun apkMeta(
        context: Context,
        paths: List<String>,
    ): List<Map<String, Any?>> {
        val out = paths.map { p ->
            val pm = try {
                context.packageManager.getPackageArchiveInfo(p, 0)
            } catch (_: Throwable) {
                null
            }
            if (pm != null) {
                pmCount.incrementAndGet()
                mapOf(
                    "path" to p,
                    "pkg" to pm.packageName,
                    "ver" to pm.versionName,
                )
            } else {
                val axml = ApkManifest.parse(p)
                if (axml?.pkg != null) axmlCount.incrementAndGet()
                mapOf(
                    "path" to p,
                    "pkg" to axml?.pkg,
                    "ver" to axml?.versionName,
                )
            }
        }
        val ok = out.count { it["pkg"] != null }
        Log.i(TAG, "apkMeta: ${paths.size} apks, $ok parsed, " +
                "samples=${out.take(3).joinToString { "${(it["pkg"] ?: "null")}" }}")
        // 持久化诊断（logcat 会被系统刷掉；此文件 adb 可直接拉取）
        try {
            val f = File(
                context.getExternalFilesDir(null) ?: context.filesDir,
                "apkmeta_debug.txt",
            )
            f.writeText(buildString {
                appendLine("time=${System.currentTimeMillis()} n=${paths.size} parsed=$ok pm=${pmCount.get()} axml=${axmlCount.get()}")
                for (m in out.take(30)) {
                    appendLine("${m["pkg"]} | ${m["ver"]} | ${m["path"]}")
                }
            })
        } catch (_: Throwable) {
        }
        return out
    }

    private val pmCount = java.util.concurrent.atomic.AtomicInteger()
    private val axmlCount = java.util.concurrent.atomic.AtomicInteger()

    /** 头部指纹：前 bytes 字节的 MD5（查重快速比对用，比全文件哈希快几个量级） */
    fun hashHead(path: String, bytes: Int = 1 shl 20): Map<String, Any?> {
        val f = File(path)
        val t0 = System.currentTimeMillis()
        if (f.isFile && f.canRead()) {
            return try {
                val md = java.security.MessageDigest.getInstance("MD5")
                f.inputStream().use { ins ->
                    val buf = ByteArray(bytes)
                    var n = 0
                    while (n < buf.size) {
                        val r = ins.read(buf, n, buf.size - n)
                        if (r < 0) break
                        n += r
                    }
                    md.update(buf, 0, n)
                }
                mapOf(
                    "ok" to true,
                    "md5" to hex(md.digest()),
                    "elapsedMs" to (System.currentTimeMillis() - t0),
                )
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: t.toString()))
            }
        }
        if (PrivShell.tier() == PrivShell.Tier.ROOT) {
            val raw = RootScanner.toRaw(path)
            // pipefail：head 读不到文件时 md5sum 仍会给出"空输入"的摘要，不能当成成功。
            val res = PrivShell.run("set -o pipefail; head -c $bytes ${shq(raw)} 2>/dev/null | md5sum")
            if (res.ok) {
                val h = res.out.trim().split(Regex("\\s+")).firstOrNull()
                if (h != null) {
                    return mapOf(
                        "ok" to true,
                        "md5" to h,
                        "elapsedMs" to (System.currentTimeMillis() - t0),
                    )
                }
            }
            return mapOf("ok" to false, "error" to "读取失败: rc=${res.code}")
        }
        return mapOf("ok" to false, "error" to "无权限读取该文件")
    }

    private fun hex(bytes: ByteArray): String {
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val v = b.toInt() and 0xFF
            sb.append("0123456789abcdef"[v ushr 4])
            sb.append("0123456789abcdef"[v and 0xF])
        }
        return sb.toString()
    }

    fun open(context: Context, path: String): String? {
        val f = File(path)
        if (!f.isFile) return "无法打开（不是常规文件）"
        if (!f.canRead()) {
            return "该文件位于系统保护区域（如 Android/data），暂不支持直接打开；" +
                    "可先在浏览中复制到可见区域"
        }
        return try {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uriFor(context, f), mimeOf(f))
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            context.startActivity(Intent.createChooser(intent, "选择打开方式"))
            null
        } catch (t: Throwable) {
            "没有应用可以打开它：${t.message}"
        }
    }

    fun share(context: Context, paths: List<String>): String? {
        val files = paths.map(::File).filter { it.isFile && it.canRead() }
        if (files.size < paths.size) {
            return "部分文件位于系统保护区域，暂不支持分享"
        }
        if (files.isEmpty()) return "没有可分享的文件"
        return try {
            val uris = ArrayList<Uri>(files.map { uriFor(context, it) })
            val intent = if (uris.size == 1) {
                Intent(Intent.ACTION_SEND).apply {
                    type = mimeOf(files[0])
                    putExtra(Intent.EXTRA_STREAM, uris[0])
                }
            } else {
                Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                    type = "*/*"
                    putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                }
            }
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            context.startActivity(Intent.createChooser(intent, "分享"))
            null
        } catch (t: Throwable) {
            "分享失败：${t.message}"
        }
    }

    // ---------- 写操作（需 UI 确认） ----------

    /** 返回 null=成功，否则为错误信息。应用 UID 失败时可安全回退特权 helper。 */
    fun rename(db: SQLiteDatabase, path: String, newName: String, trimName: Boolean = true): String? {
        val old = File(path)
        val clean = if (trimName) newName.trim() else newName
        if (!BatchRename.validName(clean)) return "文件名不合法"
        DestructiveGuard.reject(old.absolutePath)?.let { return it }
        val tier = PrivShell.tier()
        val oldVisible = existsNoFollow(old)
        if (!oldVisible && tier == PrivShell.Tier.NONE) {
            return "文件不存在（可能已被移动）"
        }
        if (old.name == clean) return null
        val target = File(old.parentFile, clean)
        val rawOld = renameBackendPath(old.absolutePath, tier)
        val rawNew = renameBackendPath(target.absolutePath, tier)
        val targetVisible = existsNoFollow(target)
        // 原始共享存储改名后，FUSE 的路径属性仍可能暂时缓存旧名称。
        val staleTarget = targetVisible && rawNew != target.absolutePath &&
            renamePathStates(setOf(target.absolutePath), tier)[target.absolutePath] == BatchRename.PathState.MISSING
        if (targetVisible && !staleTarget) return "已存在同名项目"

        val helper = Engine.nativeHelperPath()
            ?: return "重命名失败（原生安全重命名组件缺失）"

        // 普通可见路径也必须使用内核原子 RENAME_NOREPLACE。ProcessBuilder 传参数
        // 数组，不经过 shell，路径中的空格、引号和元字符不会被重新解释。
        var renamed = false
        var canRetryPrivileged = !oldVisible || staleTarget
        if (oldVisible && !staleTarget) {
            val direct = try {
                ShellProcessRunner.run(
                    ProcessBuilder(*NativeRenameProtocol.arguments(
                        helper, old.absolutePath, target.absolutePath
                    ).toTypedArray()).start(),
                    15000
                )
            } catch (t: Throwable) {
                SuShell.Result(-1, "", t.message ?: t.toString())
            }
            when (NativeRenameProtocol.decideDirectResult(
                direct.code, existsNoFollow(old)
            )) {
                NativeRenameProtocol.DirectDecision.SUCCESS -> renamed = true
                NativeRenameProtocol.DirectDecision.CONFLICT -> return "已存在同名项目"
                NativeRenameProtocol.DirectDecision.RETRY_PRIVILEGED ->
                    canRetryPrivileged = true
                NativeRenameProtocol.DirectDecision.UNCERTAIN ->
                    return "重命名结果不确定（源路径已变化，请刷新后确认）"
            }
        }
        if (!renamed && canRetryPrivileged && tier != PrivShell.Tier.NONE) {
            if (PrivShell.needsRealRoot(rawOld) && tier != PrivShell.Tier.ROOT) {
                return "该位置只有真正的 root 才能修改（Shizuku 不够）"
            }
            // Android 8-10 toybox mv 没有可靠的 -T；调用随 APK 打包的 native
            // helper，以 renameat2(RENAME_NOREPLACE) 在内核中原子完成冲突判定。
            val r = PrivShell.run(NativeRenameProtocol.command(helper, rawOld, rawNew))
            if (!r.ok) return NativeRenameProtocol.errorMessage(r.code)
            renamed = r.ok
        }
        if (!renamed) return "重命名失败（存储权限或跨区限制）"

        // v3 结构：重命名只改一行 name（后代经 parent_id 链天然正确）
        try {
            val id = rowId(db, old.absolutePath)
            if (id != null) {
                val parentPath = old.absolutePath.substringBeforeLast('/').ifEmpty { "/" }
                db.execSQL("UPDATE entry SET name=? WHERE id=?", arrayOf(clean, id.toString()))
                // 目录改名后旧路径在内存里的目录表还留着，必须摘掉（新路径由增量登记）。
                if (isDirRow(db, id)) Engine.index.pruneDirMaps(old.absolutePath)
                applyRowDelta(db, id, parentPath, "重命名")
            }
        } catch (e: android.database.sqlite.SQLiteException) {
            // The filesystem rename has completed. Caller hints reconcile this parent.
            Engine.foldIndexLater("重命名: 库更新失败 ${e.message}")
            Log.w(TAG, "index update after rename failed", e)
        }
        Log.i(TAG, "renamed ${old.absolutePath} -> ${target.absolutePath}")
        return null
    }

    private fun isDirRow(db: SQLiteDatabase, id: Long): Boolean =
        db.rawQuery("SELECT type FROM entry WHERE id=?", arrayOf(id.toString())).use {
            it.moveToFirst() && it.getInt(0) == 1
        }

    /**
     * 改名 / 移动之后把这一行（目录还包括整棵子树）作为增量交给内存索引。
     * 子树超过阈值、目录行没有新路径之类表达不了的情况，一律回退到「置脏等折叠」。
     */
    private fun applyRowDelta(db: SQLiteDatabase, entryId: Long, rowParentPath: String, what: String) {
        val limit = FileOpsDelta.subtreeLimit(Engine.index.size())
        val rows = subtreeRowsForDelta(db, entryId, rowParentPath, limit)
        if (rows == null) {
            Engine.foldIndexLater("$what: 子树超过增量上限 $limit")
            return
        }
        when (val plan = FileOpsDelta.replace(rows, Engine.index.size(), what)) {
            is FileOpsDelta.Plan.Apply -> Engine.applyFileOpsDelta(plan.delta, what)
            is FileOpsDelta.Plan.Fallback -> Engine.foldIndexLater("$what: ${plan.reason}")
        }
    }

    private class DeltaNode(
        val id: Long,
        val parentId: Long,
        val name: String,
        val dir: Boolean,
        val size: Long,
        val mtime: Long,
    )

    /**
     * 这一行和它整棵子树在**变更之后**的样子，父行在前、子行在后。
     * 超过 [limit] 行就返回 null（先做一次带 LIMIT 的规模检查，不会把大树整个读出来）。
     */
    private fun subtreeRowsForDelta(
        db: SQLiteDatabase,
        rootId: Long,
        rootParentPath: String,
        limit: Int,
    ): List<FileOpsDelta.RowInfo>? {
        val subTree = "WITH RECURSIVE sub(id) AS (SELECT id FROM entry WHERE id=? " +
            "UNION ALL SELECT e.id FROM entry e JOIN sub s ON e.parent_id=s.id) "
        val tooBig = db.rawQuery(subTree + "SELECT id FROM sub LIMIT ?",
            arrayOf(rootId.toString(), (limit + 1).toString())).use { it.count > limit }
        if (tooBig) return null

        val nodes = ArrayList<DeltaNode>()
        db.rawQuery(
            "WITH RECURSIVE sub(id,parent_id,name,type,size,mtime,depth) AS (" +
                "SELECT id,parent_id,name,type,size,mtime,0 FROM entry WHERE id=? " +
                "UNION ALL SELECT e.id,e.parent_id,e.name,e.type,e.size,e.mtime,s.depth+1 " +
                "FROM entry e JOIN sub s ON e.parent_id=s.id) " +
                "SELECT id,parent_id,name,type,size,mtime FROM sub ORDER BY depth, id",
            arrayOf(rootId.toString()),
        ).use { c ->
            while (c.moveToNext()) {
                nodes.add(DeltaNode(
                    c.getLong(0), c.getLong(1), c.getString(2), c.getInt(3) == 1,
                    c.getLong(4), c.getLong(5)
                ))
            }
        }
        if (nodes.size > limit) return null
        if (nodes.isEmpty() || nodes.first().id != rootId) return null

        // 路径按父链重建：走到子树外面就接到调用方给的那一级目录上。
        val byId = HashMap<Long, DeltaNode>(nodes.size * 2)
        for (node in nodes) byId[node.id] = node
        val paths = HashMap<Long, String>(nodes.size * 2)
        fun pathOf(node: DeltaNode): String {
            paths[node.id]?.let { return it }
            val parent = byId[node.parentId]
            val base = if (parent != null) pathOf(parent) else rootParentPath
            val path = if (base.endsWith("/")) base + node.name else "$base/${node.name}"
            paths[node.id] = path
            return path
        }
        val out = ArrayList<FileOpsDelta.RowInfo>(nodes.size)
        for (node in nodes) {
            out.add(FileOpsDelta.RowInfo(
                entryId = node.id,
                parentId = node.parentId,
                name = node.name,
                isDir = node.dir,
                size = node.size,
                mtime = node.mtime,
                path = if (node.dir) pathOf(node) else null,
            ))
        }
        return out
    }

    private fun existsNoFollow(file: File): Boolean =
        Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)

    private fun renameBackendPath(path: String, tier: PrivShell.Tier): String =
        if (tier == PrivShell.Tier.ROOT) RootScanner.toRaw(path) else path

    internal fun batchRenamePathStates(paths: Set<String>): Map<String, BatchRename.PathState> =
        renamePathStates(paths, PrivShell.tier())

    private fun renamePathStates(paths: Set<String>, tier: PrivShell.Tier): Map<String, BatchRename.PathState> {
        if (paths.isEmpty()) return emptyMap()
        val result = HashMap<String, BatchRename.PathState>(paths.size)
        val readableParents = HashMap<File, Boolean>()
        val pending = ArrayList<Pair<String, String>>()
        var commandBytes = 0

        fun flush() {
            if (pending.isEmpty()) return
            val quotedPaths = pending.joinToString(" ") { it.second }
            val command = "set -- $quotedPaths; for vf_path do " +
                "vf_parent=\${vf_path%/*}; " +
                "if [ -e \"\$vf_path\" ] || [ -L \"\$vf_path\" ]; then printf E; " +
                "elif [ -d \"\$vf_parent\" ] && [ -r \"\$vf_parent\" ] && " +
                "[ -x \"\$vf_parent\" ]; then printf M; else printf U; fi; done"
            val output = PrivShell.run(command)
            val codes = output.out.trim()
            if (output.ok && codes.length == pending.size && codes.all { it in "EMU" }) {
                for ((index, entry) in pending.withIndex()) {
                    result[entry.first] = when (codes[index]) {
                        'E' -> BatchRename.PathState.EXISTS
                        'M' -> BatchRename.PathState.MISSING
                        else -> BatchRename.PathState.UNREADABLE
                    }
                }
            }
            pending.clear()
            commandBytes = 0
        }

        for (path in paths) {
            val backendPath = renameBackendPath(path, tier)
            if (backendPath == path) {
                val file = File(path)
                if (existsNoFollow(file)) {
                    result[path] = BatchRename.PathState.EXISTS
                    continue
                }
                val parent = file.parentFile
                val readable = parent != null && readableParents.getOrPut(parent) {
                    parent.isDirectory && parent.canRead() && parent.canExecute()
                }
                if (readable) {
                    result[path] = BatchRename.PathState.MISSING
                    continue
                }
            }
            result[path] = BatchRename.PathState.UNREADABLE
            if (tier == PrivShell.Tier.NONE ||
                (tier != PrivShell.Tier.ROOT && PrivShell.needsRealRoot(backendPath))) continue
            val quoted = shq(backendPath)
            val bytes = quoted.toByteArray(Charsets.UTF_8).size + 1
            if (commandBytes + bytes > 48_000) flush()
            pending.add(path to quoted)
            commandBytes += bytes
        }
        flush()
        return result
    }

    /** 返回 (成功数, 失败路径列表)。FUSE 失败时回退 root rm */
    fun delete(db: SQLiteDatabase, paths: List<String>): Pair<Int, List<String>> {
        var deleted = 0
        val failed = mutableListOf<String>()
        val batch = DeleteBatch()
        val gone = ArrayList<FileOpsDelta.Gone>(paths.size)
        for (p in paths) {
            // 上级目录已经在这一批里删掉的后代不必再碰，否则会被当成删除失败。
            if (batch.alreadyGone(p)) {
                deleted++
                continue
            }
            val wasDirectory = Engine.index.containsDir(p) || File(p).isDirectory
            // 行 id 必须在删库之前取：删完就查不到了。
            val id = rowId(db, p) ?: -1L
            val ok = deleteOne(db, p)
            batch.record(p, ok && wasDirectory)
            if (ok) {
                deleted++
                gone.add(FileOpsDelta.Gone(id, wasDirectory, p))
            } else {
                failed.add(p)
            }
        }
        // 这批路径里一个行都解析不出来（目录没进索引之类）就不必动索引，也不必折叠。
        if (gone.any { it.entryId > 0L }) {
            when (val plan = FileOpsDelta.delete(gone)) {
                is FileOpsDelta.Plan.Apply -> Engine.applyFileOpsDelta(plan.delta, "删除")
                is FileOpsDelta.Plan.Fallback -> Engine.foldIndexLater("删除: ${plan.reason}")
            }
        }
        Log.i(TAG, "delete: ok=$deleted failed=${failed.size}")
        return deleted to failed
    }

    private fun deleteOne(db: SQLiteDatabase, p: String): Boolean {
        if (DestructiveGuard.reject(p) != null) {
            Log.w(TAG, "delete refused outside shared storage: $p")
            return false
        }
        val f = File(p)
        if (f.exists()) {
            if (deleteRecursively(f)) {
                removeRows(db, p)
                return true
            }
        } else if (PrivShell.tier() == PrivShell.Tier.NONE) {
            removeRows(db, p)  // 文件已不在且无特权后端，清掉索引即可
            return true
        }
        if (PrivShell.tier() != PrivShell.Tier.NONE) {
            val raw = RootScanner.toRaw(p)
            if (PrivShell.needsRealRoot(raw) && PrivShell.tier() != PrivShell.Tier.ROOT) {
                return false  // 只有真 root 能删的位置
            }
            // 特权删除前在 shell 里按真实路径再核对一次（见 DestructiveGuard）。
            if (PrivShell.run(DestructiveGuard.guardedRemoveScript(shq(raw))).ok && !File(raw).exists()) {
                removeRows(db, p)
                return true
            }
        }
        return false
    }

    private fun deleteRecursively(root: File): Boolean {
        // 先收全部后代（深前浅后），再从叶子往上删
        val stack = ArrayDeque<File>()
        val ordered = ArrayDeque<File>()
        stack.push(root)
        while (stack.isNotEmpty()) {
            val d = stack.pop()
            ordered.push(d)
            if (Files.isDirectory(d.toPath(), LinkOption.NOFOLLOW_LINKS)) {
                val children = d.listFiles() ?: return false
                stack.addAll(children)
            }
        }
        var ok = true
        for (f in ordered) {
            if (!f.delete() && f.exists()) ok = false
        }
        return ok
    }

    private fun removeRows(db: SQLiteDatabase, path: String) {
        val id = rowId(db, path) ?: return
        // 以数据库里的这一行为准。目录刚被改名或移动、索引还没重新载入时，内存里的目录表
        // 仍是旧路径，按它判断会只删掉目录那一行，子项成了没有父目录的孤儿行。
        val isDir = db.rawQuery("SELECT type FROM entry WHERE id=?", arrayOf(id.toString())).use {
            it.moveToFirst() && it.getInt(0) == 1
        }
        if (isDir) {
            Db.deleteSubtree(db, id)
            Engine.index.pruneDirMaps(path)
        } else {
            db.execSQL("DELETE FROM entry WHERE id=?", arrayOf(id.toString()))
        }
    }

    /** 由路径解析 entry.id：目录走内存 dirIds，文件按 (parent_id,name) 查 */
    private fun rowId(db: SQLiteDatabase, path: String): Long? {
        Engine.index.dirId(path)?.let { return it }
        val parent = path.substringBeforeLast('/').ifEmpty { "/" }
        val pid = Engine.index.dirId(parent) ?: return null
        return db.rawQuery(
            "SELECT id FROM entry WHERE parent_id=? AND name=?",
            arrayOf(pid.toString(), path.substringAfterLast('/'))
        ).use { c -> if (c.moveToFirst()) c.getLong(0) else null }
    }

    // ---------- 复制/移动 ----------

    /** 返回 (成功数, 失败路径列表) */
    fun transfer(db: SQLiteDatabase, paths: List<String>, destDir: String, move: Boolean): Pair<Int, List<String>> {
        val succeeded = mutableListOf<String>()
        val failed = mutableListOf<String>()
        val dest = File(destDir)
        if (!dest.isDirectory) return 0 to paths

        for (src in paths) {
            val f = File(src)
            val target = File(destDir, f.name)
            // 复制只读源，所以仅目标受限；移动会移走源，两端都必须在共享存储内。
            val refused = if (move) {
                DestructiveGuard.reject(src, target.absolutePath)
            } else {
                DestructiveGuard.reject(target.absolutePath)
            }
            if (refused != null) {
                failed.add("$src → $refused")
                continue
            }
            val overlap = runCatching { TransferFiles.overlapsSource(f, target) }.getOrNull()
            if (overlap != false) {
                failed.add(if (overlap == true) "$src → 目标与源重叠" else "$src → 无法确认目标路径")
                continue
            }
            if (existsNoFollow(target)) {
                failed.add("$src → 已存在同名")
                continue
            }
            val ok = if (move) moveOne(f, target) else copyOne(f, target)
            if (ok) {
                succeeded.add(src)
                // 更新索引：移动=改行，复制=需重建（简化：触发同步）
                if (move) {
                    moveRows(db, src, target.absolutePath)
                }
            } else {
                failed.add(src)
            }
        }
        Log.i(TAG, "${if (move) "move" else "copy"}: ok=${succeeded.size} failed=${failed.size}")
        return succeeded.size to failed
    }

    private fun moveOne(src: File, target: File): Boolean {
        val helper = Engine.nativeHelperPath()
        val visible = existsNoFollow(src)
        if (helper != null && visible) {
            val direct = try {
                ShellProcessRunner.run(
                    ProcessBuilder(*NativeRenameProtocol.arguments(
                        helper, src.absolutePath, target.absolutePath,
                    ).toTypedArray()).start(),
                    15_000,
                )
            } catch (_: Exception) {
                SuShell.Result(-1, "", "")
            }
            when (NativeRenameProtocol.decideDirectResult(direct.code, existsNoFollow(src))) {
                NativeRenameProtocol.DirectDecision.SUCCESS -> return true
                NativeRenameProtocol.DirectDecision.CONFLICT,
                NativeRenameProtocol.DirectDecision.UNCERTAIN -> return false
                NativeRenameProtocol.DirectDecision.RETRY_PRIVILEGED -> Unit
            }
        }
        if (helper != null && privilegedTransferAllowed(src, target)) {
            val rawSrc = RootScanner.toRaw(src.absolutePath)
            val rawDst = RootScanner.toRaw(target.absolutePath)
            val result = PrivShell.run(
                privilegedTransferGuard(rawSrc, rawDst) +
                        NativeRenameProtocol.command(helper, rawSrc, rawDst)
            )
            if (result.ok) return true
            if (result.code == NativeRenameProtocol.EEXIST || !existsNoFollow(src)) return false
        }
        // Cross-filesystem moves remove only the entries from the completed local copy.
        return TransferFiles.copyWithoutOverwrite(src, target, removeSource = true) ==
                TransferFiles.CopyResult.SUCCESS
    }

    private fun copyOne(src: File, target: File): Boolean {
        when (TransferFiles.copyWithoutOverwrite(src, target)) {
            TransferFiles.CopyResult.SUCCESS -> return true
            TransferFiles.CopyResult.PARTIAL -> return false
            TransferFiles.CopyResult.FAILED -> Unit
        }
        val helper = Engine.nativeHelperPath() ?: return false
        if (!privilegedTransferAllowed(src, target) || existsNoFollow(target)) return false
        val rawSrc = RootScanner.toRaw(src.absolutePath)
        val rawDst = RootScanner.toRaw(target.absolutePath)
        val workDir = File(rawDst).parentFile ?: return false
        val template = shq(File(workDir, ".viewfile-transfer-XXXXXXXX").path)
        // The private staging directory is unique. The final rename never overwrites an entry.
        val result = PrivShell.run(
            privilegedTransferGuard(rawSrc, rawDst) +
                    "stage=\$(mktemp -d $template) || exit \$?; " +
                    "stage_id=\$(stat -c %d:%i \"\$stage\") || exit \$?; " +
                    "trap 'if [ \"\$(stat -c %d:%i \"\$stage\" 2>/dev/null)\" = \"\$stage_id\" ]; " +
                    "then rm -rf -- \"\$stage\"; fi' EXIT; " +
                    "cp -RP -- ${shq(rawSrc)} \"\$stage/item\" && " +
                    "${shq(helper)} --rename-noreplace \"\$stage/item\" ${shq(rawDst)}"
        )
        return result.ok
    }

    private fun privilegedTransferAllowed(src: File, target: File): Boolean {
        val tier = PrivShell.tier()
        if (tier == PrivShell.Tier.NONE) return false
        return tier == PrivShell.Tier.ROOT ||
                (!PrivShell.needsRealRoot(RootScanner.toRaw(src.absolutePath)) &&
                        !PrivShell.needsRealRoot(RootScanner.toRaw(target.absolutePath)))
    }

    /** Resolve paths again in the privileged view, where protected aliases are visible. */
    private fun privilegedTransferGuard(source: String, target: String): String {
        val parent = File(target).parent ?: return "exit 22; "
        return "src_path=\$(readlink -f ${shq(source)}) || exit 22; " +
                "dest_path=\$(readlink -f ${shq(parent)}) || exit 22; " +
                "case \"\$dest_path/\" in \"\${src_path%/}\"/*) exit 22;; esac; "
    }

    /** 移动后更新索引行（源→目标，含子树 parent 链） */
    private fun moveRows(db: SQLiteDatabase, oldPath: String, newPath: String) {
        val id = rowId(db, oldPath) ?: run {
            Engine.foldIndexLater("移动: 找不到源行 $oldPath")
            return
        }
        val newName = newPath.substringAfterLast('/')
        val newParentPath = newPath.substringBeforeLast('/').ifEmpty { "/" }
        val newPid = rowId(db, newParentPath) ?: run {
            Engine.foldIndexLater("移动: 找不到目标目录 $newParentPath")
            return
        }
        db.execSQL(
            "UPDATE OR IGNORE entry SET parent_id=?, name=? WHERE id=?",
            arrayOf(newPid.toString(), newName, id.toString())
        )
        // 旧路径在内存目录表里还留着，先摘掉；新路径由增量按库里的实际行登记。
        Engine.index.pruneDirMaps(oldPath)
        applyRowDelta(db, id, newParentPath, "移动")
    }

    // ---------- 工具 ----------

    private fun uriFor(context: Context, f: File): Uri =
        FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)

    fun mimeOf(f: File): String {
        val ext = f.extension.lowercase()
        val mapped = android.webkit.MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(ext)
        return when {
            mapped != null -> mapped
            ext == "apk" || ext == "xapk" || ext == "apks" -> "application/vnd.android.package-archive"
            ext == "zip" -> "application/zip"
            ext == "txt" || ext == "log" || ext == "md" -> "text/plain"
            else -> "application/octet-stream"
        }
    }
}
