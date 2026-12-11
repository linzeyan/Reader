package com.zeyanlin.novelreader.services

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RefusalPageTest {
    /**
     * fb20261211b: czbooks answered chapters with Cloudflare's 1015 "You are being rate limited"
     * page in 1.11.2, the app kept it as their text, and never asked for the real one again.
     */
    @Test
    fun regression_fb20261211b_aRateLimitPageIsNotAChapter() {
        val refused = listOf(
            "Error", "1015", "Ray ID: a682f3555877a1a1 •", "2026-12-11 07:59:32 UTC",
            "You are being rate limited", "What happened?",
            "The owner of this website (czbooks.net) has banned you temporarily from accessing this website.",
            "Was this page helpful?", "Yes", "No", "Thank you for your feedback!",
            "Cloudflare Ray ID: a682f3555877a1a1", "•", "Your IP:", "Click to reveal",
            "2001:db8::1", "•", "Performance & security by Cloudflare",
        )
        assertTrue(BookService.isRefusalPage(refused))
        assertFalse(BookService.isRefusalPage(listOf("滾滾長江東逝水，浪花淘盡英雄。", "話說天下大勢，分久必合。")))
        assertFalse(BookService.isRefusalPage(listOf("他說網站用了 Cloudflare，Ray ID 是什麼也不知道。")))
    }
}
