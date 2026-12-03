package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class IndexScopeTest {
    @Test
    fun normalizesRootsAndKeepsOnlyOutermostSelections() {
        val scope = IndexScope.fromChannel(mapOf("sharedRoots" to listOf(
            "/sdcard//Download/", "/storage/emulated/0/Download/Movies",
            "/data/media/0/DCIM", "/storage/emulated/0/DCIM",
        )))

        assertEquals(listOf("/storage/emulated/0/DCIM", "/storage/emulated/0/Download"), scope.sharedRoots)
        assertTrue(scope.relevantHint("/storage/emulated/0"))
        assertTrue(scope.relevantHint("/storage/emulated/0/Download/movie"))
        assertFalse(scope.relevantHint("/storage/emulated/0/Downloads"))
        assertFalse(scope.pollsShared("/storage/emulated/0"))
    }

    @Test
    fun directoryExclusionUsesPathBoundariesAndMapsProtectedAliases() {
        val scope = IndexScope.fromChannel(mapOf("excludedDirectories" to listOf(
            "/sdcard/Android/data/cache[1]", "/data/user/0/example/cache",
        )))
        val area = Area("/data/media/0/Android", "/storage/emulated/0/Android")

        assertEquals(listOf("/data/media/0/Android/data/cache[1]"), scope.rawExclusions(area))
        assertFalse(scope.allowsDirectory("/storage/emulated/0/Android/data/cache[1]/nested"))
        assertTrue(scope.allowsDirectory("/storage/emulated/0/Android/data/cache[1]note"))
        assertFalse(scope.allowsDirectory("/data/data/example/cache/subdir"))
        assertTrue(rootScanCommand(area, scope = scope).contains(" -prune -o "))
    }

    @Test
    fun protectedAreasIntersectSharedSelectionsAndKeepPrivateAreas() {
        val scope = IndexScope.fromChannel(mapOf("sharedRoots" to listOf(
            "/sdcard/Android/media", "/sdcard/Download",
        )))
        val privateArea = Area("/data/data", "/data/data", depth = 2)
        val androidArea = Area("/data/media/0/Android", "/storage/emulated/0/Android")

        assertEquals(
            listOf(Area("/data/media/0/Android/media", "/storage/emulated/0/Android/media", optionalRoot = true), privateArea),
            scope.restrictPrivilegedAreas(listOf(androidArea, privateArea)),
        )
    }

    @Test
    fun canonicalRulesRoundTripAndKeepLegacyFingerprintForDefault() {
        val scope = IndexScope.fromChannel(mapOf(
            "sharedRoots" to listOf("/sdcard/共享;\n下载"),
            "excludedExtensions" to listOf("*.TMP", ".tmp", ".Tar.Gz"),
        ))
        val restored = IndexScope.fromStorage(scope.toStorage())

        assertEquals(listOf("tar.gz", "tmp"), restored.excludedExtensions)
        assertFalse(restored.allowsFile("archive.TAR.GZ"))
        assertFalse(restored.allowsFile("download.TmP"))
        assertTrue(restored.allowsFile("attemptmp"))
        assertEquals(scope.sharedRoots, restored.sharedRoots)
        assertEquals(scope.fingerprintSuffix(), restored.fingerprintSuffix())
        assertNotEquals("", restored.fingerprintSuffix())
        assertEquals("", IndexScope.fromChannel(null).fingerprintSuffix())
        assertEquals("", IndexScope.fromChannel(mapOf("sharedRoots" to listOf("/sdcard/"))).fingerprintSuffix())
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsRootsOutsideSharedStorage() {
        IndexScope.fromChannel(mapOf("sharedRoots" to listOf("/sdcard/../other")))
    }
}
