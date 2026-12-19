package com.viewfile.viewfile.core

/** 桌面配对令牌的形式：16 字节的十六进制串，和桌面端生成的那份一致。 */
internal val PAIR_TOKEN_PATTERN = Regex("[0-9a-fA-F]{32}")

/**
 * 配对令牌只在**还没有配对**的时候接受 intent 里的那一份。
 *
 * 桌面端每次连接都是让 adb `am start` 带着 `viewfile_desktop_token` 拉起应用，而任何应用都能
 * 发起同样的启动、带上自己的令牌。如果每次都接受，别的应用就能靠反复启动把桌面端挤下线：
 * 待领取的令牌最多同时挂 8 个，最先挂的会被挤掉，真正的桌面端随后就认不上了。
 *
 * 所以：已经有一个生效中的令牌（[stored] 非空）时，后来的 intent 一律不采纳（调用方只记一条
 * 日志）。桌面端断开后令牌会在空闲超时后作废，那时再来的令牌又能被接受——也就是「重新配对」。
 */
internal fun shouldAdoptPairToken(stored: String?, incoming: String?, sessionActive: Boolean = false): Boolean {
    // 只有在「已经有桌面端连着」时才拒绝：断开后残留的令牌必须能被替换，否则再也配不上对。
    if (sessionActive && !stored.isNullOrEmpty()) return false
    return incoming != null && PAIR_TOKEN_PATTERN.matches(incoming)
}
