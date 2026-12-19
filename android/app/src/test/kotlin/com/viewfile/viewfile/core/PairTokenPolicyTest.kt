package com.viewfile.viewfile.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 配对令牌的采纳规则：只有「还没有配对」时才接受 intent 带来的令牌。
 *
 * 桌面端每次连接都用 adb `am start` 带上 `viewfile_desktop_token` 拉起应用，任何应用都能发同样的
 * 启动；如果每次都采纳，别的应用就能反复挤掉待领取的令牌，把真正的桌面端踢下线。
 */
class PairTokenPolicyTest {
    private val token = "0123456789abcdef0123456789abcdef"

    @Test
    fun acceptsTheFirstTokenOnly() {
        assertTrue(shouldAdoptPairToken(null, token))
        assertTrue(shouldAdoptPairToken("", token))
    }

    @Test
    fun aLiveSessionCannotBeEvictedByAnotherStart() {
        assertFalse(shouldAdoptPairToken(token, token, sessionActive = true))
        assertFalse(shouldAdoptPairToken(token, "fedcba9876543210fedcba9876543210", sessionActive = true))
    }

    @Test
    fun aStaleTokenIsReplacedWhenNothingIsConnected() {
        // 断开后残留的旧令牌必须能被替换，否则一旦断开就再也配不上对。
        assertTrue(shouldAdoptPairToken(token, "fedcba9876543210fedcba9876543210", sessionActive = false))
        assertTrue(shouldAdoptPairToken("", "fedcba9876543210fedcba9876543210"))
    }

    @Test
    fun rejectsMalformedTokens() {
        assertFalse(shouldAdoptPairToken(null, null))
        assertFalse(shouldAdoptPairToken(null, ""))
        assertFalse(shouldAdoptPairToken(null, "not-a-token"))
        assertFalse(shouldAdoptPairToken(null, token + "0"))
        assertFalse(shouldAdoptPairToken(null, token.substring(0, 31)))
    }
}
