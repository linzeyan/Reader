package com.zeyanlin.novelreader.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The line over the sign-in web view is all that says where a typed password goes, so it has to
 * name where the view is now, not where the rule sent it.
 */
class SignInSiteTest {
    private val asked = "https://book.example/login"

    @Test
    fun aPageThatMovesOnIsNamedByWhereItWent() {
        assertEquals("elsewhere.example", signInSite("https://elsewhere.example/login?next=book.example", asked))
        assertEquals("evil.example", signInSite("https://book.example@evil.example/", asked))
    }

    @Test
    fun beforeAnyPageHasArrivedTheAskedAddressIsNamed() {
        assertEquals("book.example", signInSite(null, asked))
        assertEquals("book.example", signInSite("about:blank", asked))
    }

    @Test
    fun anythingButHttpsIsShownWhole() {
        assertEquals("http://book.example/login", signInSite("http://book.example/login", asked))
        assertEquals("data:text/html,hi", signInSite("data:text/html,hi", asked))
    }
}
