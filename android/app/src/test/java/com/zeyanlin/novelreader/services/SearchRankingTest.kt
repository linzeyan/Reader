package com.zeyanlin.novelreader.services

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SearchRankingTest {
    private fun hit(title: String) = SearchResult("s|$title", "s", "S", title, title)

    // The book the reader typed goes first, whichever script the site wrote it in.
    @Test
    fun exactTitleLeadsInEitherScript() {
        val ranked = SearchRanking.rank(listOf(hit("斗罗大陆外传"), hit("鬥羅大陸"), hit("斗罗大陆")), "斗羅大陸")
        assertEquals(listOf("鬥羅大陸", "斗罗大陆"), ranked.exact.map { it.title })
        assertEquals(listOf("斗罗大陆外传"), ranked.partial.map { it.title })
    }

    // A site that answers every query with the same list must not pass that list off as near
    // misses: a title sharing fewer than two characters with the query goes.
    @Test
    fun dropsTitlesSharingFewerThanTwoCharacters() {
        val ranked = SearchRanking.rank(listOf(hit("詭秘之主"), hit("大奉打更人"), hit("劍道第一仙"), hit("雪中悍刀行")), "劍來")
        assertTrue(ranked.exact.isEmpty())
        assertTrue(ranked.partial.map { it.title }.toString(), ranked.partial.isEmpty())
    }

    // Near misses are capped, and the ones holding the whole query come before the ones that
    // merely share characters with it.
    @Test
    fun keepsAtMostFiveNearMissesWholeQueryFirst() {
        val titles = listOf("來劍", "劍來之後", "劍與來客", "劍來前傳", "有劍有來", "劍來後傳", "來了一劍")
        val ranked = SearchRanking.rank(titles.map(::hit), "劍來")
        assertEquals(SearchRanking.PARTIAL_LIMIT, ranked.partial.size)
        assertEquals(listOf("劍來之後", "劍來前傳", "劍來後傳"), ranked.partial.take(3).map { it.title })
    }

    @Test
    fun sitesOrderExactThenNearThenWallThenNothing() {
        val exact = SiteSearchOutcome("a", "A", listOf(hit("劍來")), exactCount = 1)
        val near = SiteSearchOutcome("b", "B", listOf(hit("劍來前傳")))
        val wall = SiteSearchOutcome("c", "C", emptyList(), failure = "challenge", challenge = "https://c.example")
        val empty = SiteSearchOutcome("d", "D", emptyList())
        val broken = SiteSearchOutcome("e", "E", emptyList(), failure = "timed out")
        assertEquals(listOf(3, 2, 3, 1, 0), listOf(empty, wall, broken, near, exact).map(SearchRanking::tier))
    }
}
