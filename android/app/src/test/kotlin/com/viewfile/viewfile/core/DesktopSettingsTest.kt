package com.viewfile.viewfile.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * 随索引帧下发的「手机侧状态」契约：紧凑数据库按页大小推、拿不到的值是 null（界面显示「未知」）。
 */
class DesktopSettingsTest {
    @Test
    fun mapsKnownValuesAndDerivesCompactDatabaseFromPageSize() {
        val settings = desktopSettingsOf(
            deep = true,
            system = false,
            pageSize = 8192L,
            root = true,
            storage = true,
            watchMode = "inotify",
            entries = 440_582,
        )
        assertEquals(true, settings["deep"])
        assertEquals(false, settings["system"])
        assertEquals(true, settings["compact"])
        assertEquals(true, settings["root"])
        assertEquals(true, settings["storage"])
        assertEquals("inotify", settings["watch"])
        assertEquals(440_582, settings["entries"])
    }

    @Test
    fun aDefaultPageSizeMeansCompactDatabaseIsOff() {
        assertEquals(false, desktopSettingsOf(null, null, 4096L, null, null, null, null)["compact"])
    }

    @Test
    fun unknownValuesStayNullInsteadOfBeingFaked() {
        val settings = desktopSettingsOf(null, null, null, null, null, null, null)
        for (key in listOf("deep", "system", "compact", "root", "storage", "watch", "entries")) {
            assertNull("$key must stay unknown", settings[key])
        }
    }

    @Test
    fun theMapKeepsTheKeysTheDesktopReads() {
        val settings = desktopSettingsOf(true, true, 8192L, false, false, "fanotify", 1)
        assertEquals(
            setOf("deep", "system", "compact", "root", "storage", "watch", "entries"),
            settings.keys,
        )
    }
}
