package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DestructiveGuardTest {
    // Kotlin 层和 shell 层对同一份清单必须给出相同的结论。
    private val allowed = listOf(
        "/storage/emulated/0/Download",
        "/storage/emulated/0/Download/a.txt",
        "/storage/emulated/10/Documents/报告 2026.pdf",
        "/storage/1234-5678/DCIM",
        "/storage/1234-5678/DCIM/Camera/a.jpg",
        "/sdcard/Download",
        "/mnt/sdcard/Music",
        "/data/media/0/Download",
    )

    private val rejected = listOf(
        "/",
        "/storage",
        "/storage/emulated",
        "/storage/emulated/0",
        "/storage/emulated/0/",
        "/storage/1234-5678",
        "/storage/1234-5678/",
        "/sdcard",
        "/data",
        "/data/media",
        "/data/media/0",
        "/data/data/com.example",
        "/data/adb",
        "/system",
        "/system/priv-app",
        "/vendor/bin",
        "/product",
        "/proc/1",
        "/sys/devices",
        "/dev/block",
        "/metadata",
        "/cache",
        "/mnt",
        "/data/user/0/com.example",
        "",
        "relative/path",
        "/sdcard/\u0000",
    )

    @Test
    fun `entries inside shared storage are allowed`() {
        for (path in allowed) {
            assertTrue(path, DestructiveGuard.insideSharedStorage(path))
        }
        assertNull(DestructiveGuard.reject("/storage/emulated/0/Download/a", "/data/media/0/b"))
        // 存储根目录本身不算 "里面的条目"。
        assertNotNull(DestructiveGuard.reject("/storage/emulated/0/Download/a", "/storage/emulated/0"))
    }

    @Test
    fun `storage roots and system directories are rejected`() {
        for (path in rejected) {
            assertFalse(path, DestructiveGuard.insideSharedStorage(path))
        }
        assertEquals(
            DestructiveGuard.OUTSIDE_SHARED_STORAGE,
            DestructiveGuard.reject("/storage/emulated/0/ok", "/data"),
        )
    }

    @Test
    fun `dot segments cannot escape shared storage`() {
        assertFalse(DestructiveGuard.insideSharedStorage("/sdcard/../../data"))
        assertFalse(DestructiveGuard.insideSharedStorage("/storage/emulated/0/Download/.."))
        assertFalse(DestructiveGuard.insideSharedStorage("/sdcard/.."))
        assertTrue(DestructiveGuard.insideSharedStorage("/sdcard/./Download/../Music"))
        assertEquals("/a/c", DestructiveGuard.normalize("/a/./b/../c/"))
        assertNull(DestructiveGuard.normalize("/../a"))
    }

    @Test
    fun `the privileged remove only runs after resolving the real path`() {
        assertEquals(
            "vf_real=\$(readlink -f -- '/data/media/0/a b') || exit 23; vf_ok=; " +
                "case \"\$vf_real\" in /storage/emulated/*/*) vf_ok=1 ;; /storage/emulated/*) ;; " +
                "/storage/*/*) vf_ok=1 ;; /sdcard/*) vf_ok=1 ;; /mnt/sdcard/*) vf_ok=1 ;; " +
                "/data/media/*/*) vf_ok=1 ;; esac; [ -n \"\$vf_ok\" ] || exit 23; " +
                "rm -rf -- '/data/media/0/a b'",
            DestructiveGuard.guardedRemoveScript("'/data/media/0/a b'"),
        )
        val script = DestructiveGuard.guardedRemoveScript("'/storage/emulated/0/a b'")
        // rm is the only state-changing command and sits after the check.
        assertEquals(1, Regex("rm -rf --").findAll(script).count())
        assertTrue(script.indexOf("|| exit 23; rm -rf -- ") > script.indexOf("case \"\$vf_real\" in"))
    }

    @Test
    fun `the shell check agrees with the Kotlin guard`() {
        for (path in allowed) assertTrue(path, shellAllows(path))
        for (path in rejected) assertFalse(path, shellAllows(path))
        // 存储根目录必须停在专门的拒绝分支上，不能落进通用的 /storage 规则。
        assertTrue(
            DestructiveGuard.guardedRemoveScript("''").contains("/storage/emulated/*) ;; /storage/*/*)")
        )
    }

    /** 按 mksh `case` 的语义复算脚本：首条命中的分支为准，`*` 可以跨斜杠。 */
    private fun shellAllows(raw: String): Boolean {
        // 脚本拿到的是 readlink -f 的结果，即折叠过的真实路径。
        val real = DestructiveGuard.normalize(raw) ?: return false
        val branches = DestructiveGuard.guardedRemoveScript("''")
            .substringAfter("case \"\$vf_real\" in ")
            .substringBefore("esac; ")
            .split(";; ")
            .map { it.trim() }
            .filter { it.isNotEmpty() }
        for (branch in branches) {
            val regex = Regex(
                "^" + branch.substringBefore(")").map { if (it == '*') ".*" else Regex.escape(it.toString()) }
                    .joinToString("") + "$",
            )
            if (regex.matches(real)) return branch.endsWith("vf_ok=1")
        }
        return false
    }
}
