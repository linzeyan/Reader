package com.zeyanlin.novelreader.services

object SearchRanking {
    const val PARTIAL_LIMIT = 5

    class Ranked(val exact: List<SearchResult>, val partial: List<SearchResult>)

    private class Near(val result: SearchResult, val contains: Boolean, val shared: Int, val order: Int)

    fun rank(results: List<SearchResult>, query: String): Ranked {
        val wanted = folded(query)
        if (wanted.isEmpty()) return Ranked(emptyList(), emptyList())
        val wantedCharacters = wanted.codePoints().toArray().toSet()
        val required = minOf(2, wantedCharacters.size)

        val exact = mutableListOf<SearchResult>()
        val near = mutableListOf<Near>()
        results.forEachIndexed { order, result ->
            val title = folded(result.title)
            if (title == wanted) {
                exact += result
                return@forEachIndexed
            }
            val shared = title.codePoints().toArray().toSet().count { it in wantedCharacters }
            if (shared >= required) near += Near(result, title.contains(wanted), shared, order)
        }
        val partial = near
            .sortedWith(compareByDescending<Near> { it.contains }.thenByDescending { it.shared }.thenBy { it.order })
            .take(PARTIAL_LIMIT)
            .map { it.result }
        return Ranked(exact, partial)
    }

    fun tier(outcome: SiteSearchOutcome): Int = when {
        outcome.exactCount > 0 -> 0
        outcome.results.isNotEmpty() -> 1
        outcome.failure != null && outcome.challenge != null -> 2
        else -> 3
    }

    fun folded(text: String): String {
        val simplified = ChineseText.rendered(text, ChineseScript(ChineseScript.Depth.CHARACTERS, ChineseScript.Target.SIMPLIFIED))
        val kept = StringBuilder()
        simplified.lowercase().codePoints().filter { Character.isLetterOrDigit(it) }.forEach { kept.appendCodePoint(it) }
        return kept.toString()
    }
}
