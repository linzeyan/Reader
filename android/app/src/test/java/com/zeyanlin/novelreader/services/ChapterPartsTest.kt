package com.zeyanlin.novelreader.services

import com.zeyanlin.novelreader.siterules.ExtractorScript
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The iOS `ComicChapterPartsTests`, less the web view: one chapter split over several pages. */
class ChapterPartsTest {
    private val rule = SiteRule.decode(
        """
        {
          "id": "demo-parts", "name": "Demo Parts", "host": "comic.test", "kind": "comic",
          "urls": {
            "book": "https://comic.test/b/{bookId}",
            "catalog": "https://comic.test/b/{bookId}",
            "chapter": "https://comic.test/c/{chapterId}"
          },
          "idPatterns": { "bookId": "/b/(\\d+)", "chapterId": "/c/(\\d+)" },
          "book": { "title": { "meta": "og:title" } },
          "catalog": { "container": "#chapters", "linkSelector": "a", "order": "ascending" },
          "images": {
            "strategies": [{ "type": "dom", "selector": "#pics img", "attributes": ["data-src"] }],
            "waitFor": "#pics.final",
            "nextPageSelector": "a#next"
          }
        }
        """.trimIndent(),
    )

    private fun urls(host: String, pages: IntRange) = pages.map { "https://$host.test/5/$it.jpg?host=$host" }

    // One link is both "next part" and "next chapter"; only the chapter id tells them apart.
    @Test
    fun aLinkIsFollowedOnlyWhileItStaysInTheChapter() {
        assertEquals("https://comic.test/c/5_2", BookService.nextPart("https://comic.test/c/5_2", "5", rule))
        assertNull(BookService.nextPart("https://comic.test/c/6", "5", rule))
        assertNull(BookService.nextPart("https://comic.test/c/51", "5", rule))
        assertNull("the last chapter's dead link", BookService.nextPart("javascript:;", "5", rule))
        assertNull(BookService.nextPart(null, "5", rule))
    }

    @Test
    fun joiningDropsOnlyWhatTheNextPartRepeats() {
        assertEquals(urls("a", 1..3), BookService.joining(emptyList(), urls("a", 1..3)))
        assertEquals(urls("a", 1..3) + urls("b", 4..6), BookService.joining(urls("a", 1..3), urls("b", 4..6)))
        assertEquals(urls("a", 1..50) + urls("b", 51..96), BookService.joining(urls("a", 1..50), urls("b", 47..96)))
        assertEquals(urls("a", 1..5), BookService.joining(urls("a", 1..5), urls("b", 4..5)))
    }

    private fun read(parts: List<IntRange>): Pair<List<String>, Int> {
        var asked = 0
        val whole = runBlocking {
            BookService.wholeChapter("https://comic.test/c/5?n=0", "5", rule) {
                check(asked < 100) { "still asking the site after $asked parts" }
                val part = asked++
                ExtractorScript.ComicImagesPayload(
                    imageURLs = urls("m$part", parts.getOrElse(part) { parts.last() }),
                    nextPageURL = "https://comic.test/c/${if (part == parts.lastIndex && parts.last().last == 9) 6 else 5}?n=${part + 1}",
                )
            }
        }
        return whole.imageURLs.map { it.substringAfter("/5/").substringBefore(".jpg") } to asked
    }

    // A last part whose link carries something new every time is a different address for ever.
    @Test
    fun regression_fb20261230c_linksThatGoInCirclesEndTheChapter() {
        assertEquals(listOf("1", "2", "3", "4") to 4, read(listOf(1..2, 3..4)))
    }

    // One part served twice is not that: what follows it is still read.
    @Test
    fun regression_fb20261230c_aPartServedTwiceDoesNotEndTheChapter() {
        assertEquals((1..9).map(Int::toString) to 4, read(listOf(1..3, 4..6, 4..6, 7..9)))
    }

    @Test
    fun theExtractorIsAskedForTheNextLink() {
        assertEquals("#pics.final", rule.images?.waitFor)
        assertTrue("\"nextPageSelector\":\"a#next\"" in ExtractorScript.comicImages(rule))
    }
}
