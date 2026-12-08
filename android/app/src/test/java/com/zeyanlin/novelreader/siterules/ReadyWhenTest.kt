package com.zeyanlin.novelreader.siterules

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ReadyWhenTest {
    private fun catalog(extra: String = "", container: String = "#list", link: String = "a") =
        SiteRule.json.decodeFromString(
            SiteRule.Catalog.serializer(),
            """{"container":"$container","linkSelector":"$link","order":"ascending"$extra}""",
        )

    private val comicRule = SiteRule.decode(
        """
        {
          "id": "ready-comic", "name": "Ready Comic", "host": "comic.test", "kind": "comic",
          "urls": {
            "book": "https://comic.test/b/{bookId}",
            "catalog": "https://comic.test/b/{bookId}",
            "chapter": "https://comic.test/c/{chapterId}"
          },
          "idPatterns": { "bookId": "/b/(\\d+)", "chapterId": "/c/(\\d+)" },
          "book": { "title": { "meta": "og:title" } },
          "catalog": { "container": "#chapters", "linkSelector": "a", "order": "ascending" },
          "images": { "strategies": [{ "type": "global", "arrayPath": "newImgs" }] }
        }
        """.trimIndent(),
    )

    @Test
    fun aCatalogIsReadyWhenItsLinksMatch() {
        assertEquals("#list a", catalog().readySelector)
    }

    @Test
    fun waitForIsTheReadySelectorWhereTheRuleHasOne() {
        assertEquals("#late li", catalog(",\"waitFor\":\"#late li\"").readySelector)
    }

    @Test
    fun aSelectorThatCannotBeSaidAsOneIsNotReady() {
        assertNull(catalog(container = "#a, #b").readySelector)
        assertNull(catalog(link = "a, b").readySelector)
        assertNull(catalog(",\"lines\":true").readySelector)
        assertNull(catalog(",\"json\":{\"arrayPath\":\"d\",\"idKey\":\"i\",\"titleKey\":\"t\"}").readySelector)
        assertNull(catalog(link = "").readySelector)
    }

    @Test
    fun matchesQuotesTheSelectorAsAJsString() {
        assertEquals("!!document.querySelector(\"#list a\")", ExtractorScript.matches("#list a"))
        assertEquals(
            "!!document.querySelector(\"a[href=\\\"/c/1\\\"]\")",
            ExtractorScript.matches("a[href=\"/c/1\"]"),
        )
    }

    @Test
    fun comicImagesReadyAsksTheExtractorItself() {
        val ready = ExtractorScript.comicImagesReady(comicRule)
        assertFalse("placeholder left unfilled", "__EXTRACT__" in ready || "__CFG__" in ready || "__HELPERS__" in ready)
        assertTrue("newImgs" in ready)
        assertTrue("r.imageURLs.length > 0" in ready)
    }
}
