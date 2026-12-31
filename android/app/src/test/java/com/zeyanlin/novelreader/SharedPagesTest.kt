package com.zeyanlin.novelreader

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Any app can send a share, so one adds nothing until the reader has seen the address and said yes.
 * Waiting must not lose a share or add it twice.
 */
class SharedPagesTest {
    private val added = mutableListOf<List<String>>()
    private var busy = false
    private val shares = SharedPages { urls -> !busy && added.add(urls) }

    @Test
    fun aShareWaitsForTheReader() {
        assertTrue(shares.offer("看這本 https://a.example/book/1。"))
        assertEquals(listOf("https://a.example/book/1"), shares.pending.value)
        assertEquals(emptyList<List<String>>(), added)
    }

    @Test
    fun yesAddsItOnceHoweverOftenItIsSaid() {
        shares.offer("https://a.example/book/1")
        assertTrue(shares.confirm())
        assertEquals(false, shares.confirm())
        assertEquals(listOf(listOf("https://a.example/book/1")), added)
    }

    @Test
    fun noAddsNothing() {
        shares.offer("https://a.example/book/1")
        shares.cancel()
        shares.confirm()
        assertEquals(emptyList<List<String>>(), added)
    }

    @Test
    fun sharesMadeInARowGoInTogetherAndTheSameAddressOnce() {
        shares.offer("https://a.example/book/1")
        shares.offer("https://a.example/book/2")
        shares.offer("https://a.example/book/1")
        shares.confirm()
        assertEquals(listOf(listOf("https://a.example/book/1", "https://a.example/book/2")), added)
    }

    @Test
    fun aShareRefusedWhileABatchRunsIsStillWaiting() {
        busy = true
        shares.offer("https://a.example/book/1")
        assertEquals(false, shares.confirm())
        busy = false
        assertTrue(shares.confirm())
        assertEquals(listOf(listOf("https://a.example/book/1")), added)
    }

    @Test
    fun textWithNoAddressIsNotHeld() {
        assertEquals(false, shares.offer("只是一段筆記"))
        assertEquals(emptyList<String>(), shares.pending.value)
    }
}
