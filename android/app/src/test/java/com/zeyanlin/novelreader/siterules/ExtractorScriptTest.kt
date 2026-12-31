package com.zeyanlin.novelreader.siterules

import kotlinx.serialization.builtins.serializer
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a rule or a page says goes into a script as a value, whatever it is spelled like. */
class ExtractorScriptTest {
    private fun quoted(value: String) = SiteRule.json.encodeToString(String.serializer(), value)

    // A value that spelled a later placeholder was itself filled in, which closed its quotes early:
    // the second value then ran as code in the site's page.
    @Test
    fun regression_fb20261231b_aValueThatSpellsAPlaceholderStaysAValue() {
        val first = quoted("/book/__CHAPTERPATTERN__ __HELPERS__ (\\d+)\$1")
        val second = quoted(");alert(document.cookie);//")
        val probe = ExtractorScript.fill("resultsProbe", "__BOOKPATTERN__" to first, "__CHAPTERPATTERN__" to second)
        assertTrue(probe.contains(first))
        assertTrue(probe.contains(second))

        val base = "https://demo.test/__HEADING__/__WHOLEPAGE__"
        val heading = ");alert(1);//__WHOLEPAGE__"
        val article = ExtractorScript.article(base, heading, wholePage = true)
        assertTrue(article.contains(quoted(base)))
        assertTrue(article.contains(quoted(heading)))
    }

    @Test
    fun noPlaceholderIsLeftInAScript() {
        val scripts = listOf(
            ExtractorScript.fill("resultsProbe", "__BOOKPATTERN__" to "\"a\"", "__CHAPTERPATTERN__" to "\"b\""),
            ExtractorScript.article("https://demo.test/", null, wholePage = false),
            ExtractorScript.submitForm("https://demo.test/", "q", "x", SiteRule.Search.Method.GET),
        )
        for (script in scripts) assertTrue(script, !Regex("__[A-Z]+__").containsMatchIn(script))
    }
}
