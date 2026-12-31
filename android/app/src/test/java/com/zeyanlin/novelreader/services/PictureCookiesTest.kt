package com.zeyanlin.novelreader.services

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.net.URI
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** A picture is asked for with the web view's cookies: the ones of the host asked, wherever a redirect leads. */
class PictureCookiesTest {
    /** Answers every request with [reply] and keeps the headers it was sent; on every loopback name. */
    private class Origin(private val reply: (path: String) -> String) {
        private val socket = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val port = socket.localPort
        val asked = LinkedBlockingQueue<Map<String, String>>()

        init {
            thread(isDaemon = true) {
                while (true) {
                    val client = runCatching { socket.accept() }.getOrNull() ?: return@thread
                    client.use {
                        val lines = generateSequence(it.getInputStream().bufferedReader()::readLine).takeWhile(String::isNotEmpty).toList()
                        asked += lines.drop(1).associate { line -> line.substringBefore(':').lowercase() to line.substringAfter(':').trim() }
                        it.getOutputStream().write(reply(lines.first().split(' ')[1]).toByteArray())
                    }
                }
            }
        }

        fun next(): Map<String, String> = checkNotNull(asked.poll(5, TimeUnit.SECONDS)) { "never asked" }

        fun stop() = socket.close()
    }

    private fun redirect(to: String) = "HTTP/1.1 302 Found\r\nLocation: $to\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

    private val picture = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\npic"

    private val origins = mutableListOf<Origin>()

    private fun origin(reply: (String) -> String) = Origin(reply).also(origins::add)

    @After
    fun stop() = origins.forEach(Origin::stop)

    private val jar = mapOf("127.0.0.1" to "session=site", "localhost" to "cdn=own")

    private fun cookies(url: String) = jar[URI(url).host]

    private val referer = mapOf("Referer" to "https://demo.test/1")

    @Test
    fun regression_fb20261231c_aRedirectToAnotherHostDoesNotCarryTheCookies() {
        val cdn = origin { picture }
        val site = origin { redirect("http://localhost:${cdn.port}/1.jpg") }

        assertEquals(200, get("http://127.0.0.1:${site.port}/1.jpg", referer, 5_000, ::cookies).status)

        assertEquals("session=site", site.next()["cookie"])
        val landed = cdn.next()
        assertEquals("cdn=own", landed["cookie"])
        // The picture host checks where the reader came from, as before.
        assertEquals("https://demo.test/1", landed["referer"])

        assertEquals(200, get("http://127.0.0.1:${site.port}/2.jpg", referer, 5_000) { url -> cookies(url).takeIf { "127.0.0.1" in url } }.status)
        site.next()
        assertNull(cdn.next()["cookie"])
    }

    @Test
    fun aRedirectWithinTheSiteKeepsTheSitesCookies() {
        val site = origin { path -> if (path == "/1.jpg") redirect("/img/1.jpg") else picture }

        assertEquals(200, get("http://127.0.0.1:${site.port}/1.jpg", referer, 5_000, ::cookies).status)

        repeat(2) { assertEquals("session=site", site.next()["cookie"]) }
    }
}
