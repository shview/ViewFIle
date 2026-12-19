package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/**
 * 真的把批量列举命令跑一遍，再用生产解析器解析它的输出。
 * 设备上是 mksh + toybox，这里是本机 Git Bash 的 bash + GNU：脚本的结构问题和协议问题
 * （参数怎么传、三段怎么分、空参数、特殊文件名）在这一层就能暴露，不用等真机。
 */
class PrivilegedBatchListingShellTest {
    private val bash = File("C:/Program Files/Git/bin/bash.exe")
    private val tools = File("C:/Program Files/Git/usr/bin")
    private val display = "/storage/emulated/0/Android"

    /** 执行一个脚本文件；要求正常退出且 stderr 为空，返回 stdout 的原始字节。 */
    private fun run(script: File, vararg args: String): ByteArray {
        val process = ProcessBuilder(bash.path, script.absolutePath.replace('\\', '/'),
            *args.map { it.replace('\\', '/') }.toTypedArray())
            .apply { environment().remove("MSYSTEM") }.start()
        process.outputStream.close()
        var out = ByteArray(0)
        var err = ""
        val outThread = Thread { out = process.inputStream.readBytes() }
        val errThread = Thread { err = process.errorStream.bufferedReader().readText() }
        outThread.start()
        errThread.start()
        assertTrue("shell did not finish", process.waitFor(90, TimeUnit.SECONDS))
        outThread.join()
        errThread.join()
        assertEquals("exit code (stderr: ${err.take(300)})", 0, process.exitValue())
        assertTrue("stderr must stay empty: ${err.take(300)}", err.isBlank())
        return out
    }

    private inline fun withScript(text: String, block: (File) -> ByteArray): ByteArray {
        val file = File.createTempFile("vf-privileged-listing-", ".sh").apply { writeText(text) }
        return try {
            block(file)
        } finally {
            file.delete()
        }
    }

    /**
     * 设备上的工具都在 /system/bin；这里换成 Git Bash 自己的 /usr/bin（路径里不能有空格）。
     * 脚本写进文件再执行：设备上它由 shq 包好交给 sh -c，不经过 Windows 命令行的引号转义。
     */
    private fun shell(command: String): ByteArray = withScript(command.replace("/system/bin/", "/usr/bin/")) {
        run(it)
    }

    /** Windows 路径换成 Git Bash 里的路径。 */
    private fun msysPath(dir: File): String =
        withScript("cygpath -u \"\${1:?}\"\n") { probe -> run(probe, dir.absolutePath) }
            .decodeToString().trim()

    private fun listing(rawRoot: String, names: List<String>, scope: IndexScope = IndexScope.DEFAULT):
            PrivilegedListings {
        val area = Area(rawRoot, display)
        val requested = names.map { "$rawRoot/$it" }
        val bytes = shell(privilegedBatchListingCommand(area, requested, scope))
        val parser = PrivilegedBatchListingParser(requested.mapTo(HashSet()) {
            RootScanner.mapDisplay(it, area.raw, area.display)
        }) { RootScanner.mapDisplay(it, area.raw, area.display) }
        val binary = RootBinaryRecordParser(parser::accept)
        try {
            binary.accept(bytes)
            binary.finish()
            return parser.finish()
        } catch (problem: RuntimeException) {
            // 把原始输出带进失败信息：三段各有什么一眼能看出来。
            throw AssertionError("${problem.message}; requested=$requested; raw=" +
                bytes.decodeToString().replace("\u0000", "\\0"), problem)
        }
    }

    @Test
    fun generatedCommandRunsAndItsOutputParses() {
        assumeTrue("Git Bash is needed to execute the command",
            bash.isFile && File(tools, "stat.exe").isFile && File(tools, "xargs.exe").isFile)
        val root = Files.createTempDirectory("vf-privileged-listing-").toFile()
        try {
            val pkg = File(root, "pkg a/it's").apply { mkdirs() }
            File(pkg, "file one.txt").writeText("x")
            File(pkg, "sub").mkdir()
            File(pkg, "中文 ' 文件").writeText("yz")
            // Windows 不允许文件名里带换行（那一半由解析器单测覆盖），这里用 shell 元字符。
            File(pkg, "cmd & \$(x) ;y`z`").writeText("z")
            File(root, "empty").mkdir()
            File(root, "plain.txt").writeText("p")
            val rawRoot = msysPath(root)

            val full = listing(rawRoot, listOf("pkg a/it's", "empty", "plain.txt", "missing"))
            assertEquals(listOf("$display/pkg a/it's", "$display/empty"), full.listings.map { it.path })
            assertEquals(listOf("$display/plain.txt", "$display/missing"), full.missing)
            assertTrue(full.unstable.isEmpty())
            val children = full.listings[0].children.associateBy { it.name }
            assertEquals(setOf("file one.txt", "sub", "中文 ' 文件", "cmd & \$(x) ;y`z`"), children.keys)
            assertEquals(true, children["sub"]!!.dir)
            assertEquals(false, children["cmd & \$(x) ;y`z`"]!!.dir)
            assertEquals(1L, children["file one.txt"]!!.size)
            assertEquals(2L, children["中文 ' 文件"]!!.size)
            assertTrue(children.values.all { it.mtime > 0L })
            assertTrue(full.listings[0].mtime > 0L)
            // 空目录和“不在”是两回事：前者是一份空的列举，后者只能靠父目录来确认。
            assertTrue(full.listings[1].children.isEmpty())

            // 排除目录在 find 里就被剪掉，和扫描时的规则一致。
            val pruned = listing(rawRoot, listOf("pkg a"), IndexScope.fromChannel(mapOf(
                "excludedDirectories" to listOf("$display/pkg a/it's"))))
            assertTrue(pruned.listings.single().children.isEmpty())

            // 请求的目录全都不在：三段管道都没有参数可喂，必须干净地退出并全部报 missing。
            val none = listing(rawRoot, listOf("nope-1", "nope-2"))
            assertTrue(none.listings.isEmpty())
            assertEquals(setOf("$display/nope-1", "$display/nope-2"), none.missing.toSet())
            assertTrue(none.unstable.isEmpty())
        } finally {
            root.deleteRecursively()
        }
    }
}
