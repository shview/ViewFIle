package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 「应用数据画像」的纯逻辑：三类根的识别、子目录路径、排序规则。
 * 这些边界直接决定列表里出现哪些包、大小怎么排，全部不碰文件系统与数据库。
 */
class AppDataProfileTest {
    @Test
    fun recognisesTheThreeRootsAndOnlyTheirDirectChildren() {
        assertEquals(
            "com.example.app" to AppRootKind.PRIVATE,
            appRootOf("/data/data/com.example.app"),
        )
        assertEquals(
            "com.example.app" to AppRootKind.EXTERNAL,
            appRootOf("/storage/emulated/0/Android/data/com.example.app"),
        )
        assertEquals(
            "com.game.studio" to AppRootKind.OBB,
            appRootOf("/storage/emulated/0/Android/obb/com.game.studio"),
        )
        // 更深一层就不是「根」了：画像只需要根这一级。
        assertNull(appRootOf("/data/data/com.example.app/files"))
        assertNull(appRootOf("/storage/emulated/0/Android/data/com.example.app/cache"))
        // 不是三类根的直接子目录。
        assertNull(appRootOf("/storage/emulated/0/Android"))
        assertNull(appRootOf("/data/data"))
        assertNull(appRootOf("/storage/emulated/0/Android/data"))
    }

    @Test
    fun rejectsNamesThatAreNotPackages() {
        assertNull(appRootOf("/data/data/.trashed"))
        assertNull(appRootOf("/data/data/."))
        // 反例：路径里夹了空白/中文这类不可能出现在包名里的字符。
        assertNull(appRootOf("/data/data/中文目录"))
        assertNull(appRootOf("/data/data/a b"))
    }

    @Test
    fun acceptsPackageNamesWithDotsDashesAndDigits() {
        assertEquals("com.a-1_b.2" to AppRootKind.PRIVATE, appRootOf("/data/data/com.a-1_b.2"))
        assertEquals("a.b" to AppRootKind.PRIVATE, appRootOf("/data/data/a.b"))
    }

    @Test
    fun groupsRootsByPackageInIndexOrder() {
        val roots = appRootsOf(
            listOf(
                "/data/data/com.tencent.mm",
                "/data/data/com.tencent.mm/files",
                "/storage/emulated/0/Android/data/com.tencent.mm",
                "/storage/emulated/0/Android/obb/com.game.studio",
                "/data/data/com.example.app",
            ),
        )
        assertEquals(setOf("com.tencent.mm", "com.game.studio", "com.example.app"), roots.keys)
        assertEquals("/data/data/com.tencent.mm", roots.getValue("com.tencent.mm")[AppRootKind.PRIVATE])
        assertEquals(
            "/storage/emulated/0/Android/data/com.tencent.mm",
            roots.getValue("com.tencent.mm")[AppRootKind.EXTERNAL],
        )
        assertTrue(AppRootKind.OBB in roots.getValue("com.game.studio"))
    }

    @Test
    fun buildsSubdirectoryPathsUnderThePrivateRoot() {
        assertEquals("/data/data/com.app/cache", appSubdirPath("/data/data/com.app", "cache"))
        assertEquals("/data/data/com.app/databases", appSubdirPath("/data/data/com.app/", "databases"))
    }

    @Test
    fun ordersByTotalSizeThenPackageNameAndKeepsUnknownLast() {
        assertTrue(appProfileOrder("a", 100L, "b", 10L) < 0)
        assertTrue(appProfileOrder("a", 10L, "b", 100L) > 0)
        assertTrue(appProfileOrder("a", null, "b", 10L) > 0)
        assertTrue(appProfileOrder("a", 10L, "b", null) < 0)
        assertTrue(appProfileOrder("a", null, "b", null) < 0)
        assertTrue(appProfileOrder("b", 10L, "a", 10L) > 0)
        assertEquals(0, appProfileOrder("a", 10L, "a", 10L))
    }
}
