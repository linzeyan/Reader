package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.flow.Flow

/** How far the loaded chapters reach either side of the window, and whether the reader is heading back up them. */
data class Reach(val first: Int, val last: Int, val total: Int, val headingBack: Boolean, val pulled: Boolean)

/**
 * Emits whenever a neighbouring chapter may have come due. [pulledAtTop] is a pull or a tap back that had nowhere to
 * go: a chapter shorter than the window never scrolls, so there it is the only thing that changes.
 */
fun LazyListState.reach(pulledAtTop: () -> Boolean): Flow<Reach> = snapshotFlow {
    val info = layoutInfo
    val pulled = pulledAtTop()
    Reach(
        firstVisibleItemIndex, info.visibleItemsInfo.lastOrNull()?.index ?: 0, info.totalItemsCount,
        lastScrolledBackward || pulled, pulled,
    )
}
