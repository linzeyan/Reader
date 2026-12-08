package com.zeyanlin.novelreader.ui

data class RangeAnchor(val id: String, val ticks: Boolean)

data class RangeResult(val selection: Set<String>, val anchor: RangeAnchor)

fun anchorAfter(anchor: RangeAnchor?, old: Set<String>, new: Set<String>): RangeAnchor? {
    val added = new - old
    val removed = old - new
    val moved = when {
        added.size == 1 && removed.isEmpty() -> RangeAnchor(added.first(), true)
        removed.size == 1 && added.isEmpty() -> RangeAnchor(removed.first(), false)
        else -> anchor
    }
    return moved?.takeIf { (it.id in new) == it.ticks }
}

fun extendRange(rows: List<String>, anchor: RangeAnchor?, selection: Set<String>, to: String): RangeResult {
    val from = rows.indexOf(anchor?.id)
    val end = rows.indexOf(to)
    if (anchor == null || from < 0 || end < 0) return RangeResult(selection + to, RangeAnchor(to, true))
    val range = rows.subList(minOf(from, end), maxOf(from, end) + 1)
    return RangeResult(if (anchor.ticks) selection + range else selection - range.toSet(), RangeAnchor(to, anchor.ticks))
}
